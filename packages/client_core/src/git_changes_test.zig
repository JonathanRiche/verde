//! Git review fixture harness; no real repositories or network.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const V = std.json.Value;
const config =
    \\{"api_version":1,"host_id":"manage","label":"Manage","https_url":"https://host.example","wss_url":"wss://host.example/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":7}
;
const snapshot =
    \\{"store_revision":5,"snapshot":{"workspaces":[
    \\ {"workspace_id":"ws-1","label":"One","path":"/home/u/src/one","provider":"claude","archived":false,"terminal_layout_json":"{\"keep\":true}","threads":[{"local_thread_id":"thread","title":"Fixture","provider":"codex"}]},
    \\ {"workspace_id":"ws-closed","label":"Old","path":"/srv/old","archived":true,"threads":[]}
    \\]}}
;
const all_scopes: []const []const u8 = &.{ "chat:read", "chat:write", "runtime:read", "repository:read", "repository:write" };

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    host: h.Host,
    serial: u64 = 1,
    now: i64 = 1,

    fn init(scopes: []const []const u8, capabilities: []const []const u8) !Fixture {
        var host = try h.Host.init(std.testing.allocator, config);
        errdefer host.deinit();
        var tx = try h.Transaction.init(&host);
        defer tx.deinit();
        tx.state.lifecycle = .foreground;
        tx.state.network_available = true;
        tx.state.auth.profile_loaded = false;
        tx.state.auth.credential = .{ .runtime_id = "0123456789abcdef0123456789abcdef", .device_id = "fixture", .device_credential = "fixture", .scopes = scopes };
        try rpc.attachBearer(&tx, "fixture-token", "0123456789abcdef0123456789abcdef", "fixture-pin");
        tx.state.rpc.instance_id = "00112233445566778899aabbccddeeff";
        tx.state.rpc.phase = .ready;
        tx.state.rpc.runtime_capabilities = capabilities;
        tx.state.sync.snapshot = try h.parse(tx.allocator(), snapshot);
        const output = try tx.commit(&host, std.testing.allocator);
        std.testing.allocator.free(output);
        return .{ .arena = .init(std.testing.allocator), .host = host };
    }
    fn deinit(f: *Fixture) void {
        f.host.deinit();
        f.arena.deinit();
    }
    fn a(f: *Fixture) std.mem.Allocator {
        return f.arena.allocator();
    }
    fn value(f: *Fixture, item: anytype) !V {
        return h.parseLimit(f.a(), try h.encode(f.a(), item), h.MAX_HTTP_INPUT);
    }
    fn event(f: *Fixture, tag: []const u8, payload: anytype) !V {
        var v = try f.value(payload);
        if (v != .object) v = .{ .object = .empty };
        try v.object.put(f.a(), "type", .{ .string = tag });
        try v.object.put(f.a(), "api_version", .{ .integer = 1 });
        try v.object.put(f.a(), "now_ms", .{ .integer = f.now });
        try v.object.put(f.a(), "wall_time_ms", .{ .integer = 1790363191000 + f.now });
        return h.parseLimit(f.a(), try f.host.handle(try h.encode(f.a(), v), f.a()), h.MAX_HTTP_INPUT);
    }
    /// Returns the intent ID it used.
    fn intent(f: *Fixture, tag: []const u8, payload: anytype) ![]const u8 {
        var v = try f.value(payload);
        if (v != .object) v = .{ .object = .empty };
        const id = try std.fmt.allocPrint(f.a(), "intent-{d}", .{f.serial});
        f.serial += 1;
        try v.object.put(f.a(), "intent_id", .{ .string = id });
        _ = try f.event(tag, v);
        return id;
    }
    fn pending(f: *Fixture, method: []const u8) usize {
        var n: usize = 0;
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method)) {
            n += 1;
        };
        return n;
    }
    /// Management calls first: a success also queues sync's own snapshot.
    fn find(f: *Fixture, method: []const u8) !rpc.Call {
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method) and call.intent_id != null and h.eq(call.intent_id.?, "@git")) return call;
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method)) return call;
        return error.MissingRequest;
    }
    fn params(f: *Fixture, method: []const u8) !V {
        const call = try f.find(method);
        const bytes = try @import("auth.zig").decode64(f.a(), call.body_base64);
        return p.get(try h.parse(f.a(), bytes), "params");
    }
    fn respond(f: *Fixture, call: rpc.Call, body: []const u8) !void {
        _ = try f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = 200, .headers = .{}, .body_base64 = try rpc.encodeBase64(f.a(), body), .@"error" = @as(?u8, null) });
    }
    fn reply(f: *Fixture, method: []const u8, result: anytype) !void {
        const call = try f.find(method);
        try f.respond(call, try h.encode(f.a(), .{ .jsonrpc = "2.0", .id = call.id, .result = result }));
    }
    fn view(f: *Fixture) !V {
        const q = try h.parse(f.a(), try f.host.query("git_review", f.a()));
        try expect(p.get(q, "error") == .null);
        return p.get(q, "data");
    }
    fn receipt(f: *Fixture, id: []const u8) !h.Operation {
        for (f.host.state.receipts) |r| if (h.eq(r.operation.intent_id, id)) return r.operation;
        return error.MissingReceipt;
    }
};

const g = @import("git_changes.zig");
const review = g.m.ReviewResult{ .review_id = "review-1", .workspace_id = "ws-1", .local_thread_id = "thread", .turn_running = true, .default_action = "commit", .repos = &.{.{ .root = "/repo", .name = "repo", .branch = "main", .head = "abc", .files = &.{.{ .path = "a.zig", .status = "modified", .ownership = "mine", .additions = 2, .deletions = 1, .binary = false, .hunk_selectable = true, .preview_truncated = false, .hunks = &.{.{ .index = 0, .header = "@@ -1 +1 @@", .text = "@@ -1 +1 @@\n-a\n+b" }} }} }} };
const selection = [_]g.m.RepoSelection{.{ .root = "/repo", .files = &.{.{ .path = "a.zig" }} }};
fn loaded(f: *Fixture) !void {
    _ = try f.intent("git_review_open", .{ .workspace_id = "ws-1", .thread_id = "thread" });
    try f.reply("git.changes.review", review);
}
test "git review scopes default selection validation and longer generation deadline" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    try loaded(&f);
    const view = try f.view();
    try eql("loaded", p.s(view, "state"));
    try expect(p.yes(p.get(view, "can_commit")));
    try expect(!p.yes(p.get(view, "can_configure")));
    _ = try f.intent("git_message_generate", .{ .review_id = "review-1", .selections = selection });
    try expect((try f.find("git.changes.commit_message")).timeout_ms == 120_000);
    try f.reply("git.changes.commit_message", .{ .message = "Fixture subject", .provider = "codex", .model = "fixture" });
    try eql("ready", p.s(try f.view(), "message_state"));
    _ = try f.intent("git_commit", .{ .review_id = "review-1", .message = "Fixture subject", .selections = selection, .push = true });
    const call = try f.find("git.changes.commit");
    try expect(call.mutation);
    try expect(call.timeout_ms == 120_000);
    try f.reply("git.changes.commit", .{ .workspace_id = "ws-1", .local_thread_id = "thread", .files = 1, .repos = .{.{ .root = "/repo", .commit = "abc", .short_commit = "abc", .subject = "Fixture subject", .files = 1, .push = "rejected" }} });
    try expect(f.pending("git.changes.commit") == 0);
    try expect(f.pending("git.changes.review") == 1);
    _ = try f.intent("git_pull_push", .{ .workspace_id = "ws-1", .root = "/repo" });
    try expect((try f.find("git.changes.pull_push")).mutation);
}
test "git writes and config are gated without emitting a mutation" {
    var f = try Fixture.init(&.{"repository:read"}, &.{});
    defer f.deinit();
    try loaded(&f);
    try expect(!p.yes(p.get(try f.view(), "can_commit")));
    const id = try f.intent("git_commit", .{ .review_id = "review-1", .message = "Fixture", .selections = selection, .push = false });
    try eql("scope_denied", (try f.receipt(id)).@"error".?.code);
    try expect(f.pending("git.changes.commit") == 0);
    const config_id = try f.intent("git_config_set", .{ .commit_default_action = "commit_and_push" });
    try eql("scope_denied", (try f.receipt(config_id)).@"error".?.code);
    try expect(f.pending("config.commit.set") == 0);
}
test "git interrupted commit reuses the exact request and receipt" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    try loaded(&f);
    const id = try f.intent("git_commit", .{ .review_id = "review-1", .message = "Fixture", .selections = selection, .push = false });
    const call = try f.find("git.changes.commit");
    _ = try f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = @as(?u16, null), .headers = .{}, .body_base64 = @as(?[]const u8, null), .@"error" = .{ .kind = "network", .code = "reset" } });
    try eql("uncertain", (try f.receipt(id)).state);
    try expect(f.pending("git.changes.commit") == 0);
    try expect(f.pending("git.changes.review") == 0);
    try retryTick(&f);
    const replay = try f.params("git.changes.commit");
    try eql("review-1", p.s(replay, "review_id"));
    try eql("Fixture", p.s(replay, "message"));
    try eql("a.zig", p.s(p.rows(p.get(p.rows(p.get(replay, "selections"))[0], "files"))[0], "path"));
    try f.reply("git.changes.commit", .{ .workspace_id = "ws-1", .local_thread_id = "thread", .files = 1, .repos = .{} });
    try eql("succeeded", (try f.receipt(id)).state);
}
test "git hunk selections cannot escape frozen review" {
    try expect(g.validSelections(review, &selection));
    try expect(!g.validSelections(review, &.{.{ .root = "/other", .files = &.{.{ .path = "a.zig" }} }}));
    try expect(!g.validSelections(review, &.{.{ .root = "/repo", .files = &.{.{ .path = "a.zig", .hunks = &.{1} }} }}));
    var limited = review;
    var repo = review.repos[0];
    var file = repo.files[0];
    file.preview_truncated = true;
    repo.files = &.{file};
    limited.repos = &.{repo};
    try expect(!g.validSelections(limited, &.{.{ .root = "/repo", .files = &.{.{ .path = "a.zig", .hunks = &.{0} }} }}));
}

test "git mutation rejects 401 without auth replay" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    try loaded(&f);
    const id = try f.intent("git_commit", .{ .review_id = "review-1", .message = "Fixture", .selections = selection });
    const call = try f.find("git.changes.commit");
    try expect(!call.retry_auth);
    _ = try f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = 401, .headers = .{}, .body_base64 = "", .@"error" = @as(?u8, null) });
    try eql("failed", (try f.receipt(id)).state);
    try expect(f.pending("git.changes.commit") == 0);
}

fn retryTick(f: *Fixture) !void {
    f.now += 2_001;
    for (f.host.state.pending) |pending| if (pending.kind == .timer and h.eq(pending.purpose, "git_retry")) {
        _ = try f.event("timer_fired", .{ .timer_id = pending.id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{pending.generation}) });
        return;
    };
    return error.MissingTimer;
}

// ---- Pull requests: fixture replies only; `pr_create` never reaches a daemon.

fn prView(f: *Fixture) !V {
    const q = try h.parse(f.a(), try f.host.query("git_pull_request", f.a()));
    try expect(p.get(q, "error") == .null);
    return p.get(q, "data");
}
fn statusView(f: *Fixture) !V {
    return p.get(try h.parse(f.a(), try f.host.query("git_status", f.a())), "data");
}
fn fail(f: *Fixture, method: []const u8, code: []const u8, message: []const u8) !void {
    const call = try f.find(method);
    try f.respond(call, try h.encode(f.a(), .{ .jsonrpc = "2.0", .id = call.id, .@"error" = .{ .code = code, .message = message } }));
}
const prepared = g.m.PrPrepareResult{ .root = "/repo", .name = "repo", .branch = "feature/x", .base = "main", .repository = "owner/repo", .commits = 2, .subjects = &.{ "Add a", "Add b" }, .title = "Feature x", .body = "- Add a\n- Add b\n" };
const feature_status = g.m.RepoStatus{ .root = "/repo", .name = "repo", .branch = "feature/x", .default_branch = "main", .upstream = "origin/feature/x", .has_remote = true, .github = true, .ahead_of_default = 2 };
fn status(f: *Fixture, repo: g.m.RepoStatus) !void {
    _ = try f.intent("git_status_refresh", .{ .workspace_id = "ws-1", .thread_id = "thread" });
    try f.reply("git.changes.status", .{ .workspace_id = "ws-1", .local_thread_id = "thread", .repos = .{repo} });
}

test "git pull request prepares, takes the model text, creates and is remembered" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    try status(&f, feature_status);
    try eql("/repo", p.s(try statusView(&f), "pull_request_root"));
    try expect(p.get(try statusView(&f), "pull_request_url") == .null);

    const prepare_id = try f.intent("git_pr_prepare", .{ .workspace_id = "ws-1", .thread_id = "thread", .root = "/repo" });
    const call = try f.find("git.changes.pr_prepare");
    try expect(!call.mutation and call.timeout_ms == 60_000);
    const params = try f.params("git.changes.pr_prepare");
    try eql("thread", p.s(params, "local_thread_id"));
    try eql("/repo", p.s(params, "root"));
    try eql("preparing", p.s(try prView(&f), "state"));
    try f.reply("git.changes.pr_prepare", prepared);
    try eql("succeeded", (try f.receipt(prepare_id)).state);

    var view = try prView(&f);
    try eql("ready", p.s(view, "state"));
    try eql("Feature x\n\n- Add a\n- Add b", p.s(view, "suggestion"));
    try eql("commits", p.s(view, "suggestion_source"));
    try eql("writing", p.s(view, "message_state"));
    try eql("Writing title and description\u{2026}", p.s(view, "source_label"));
    try expect(p.yes(p.get(view, "can_create")));
    try eql("feature/x", p.s(p.get(view, "prepared"), "branch"));
    try expect((try f.find("git.changes.pr_message")).timeout_ms == 150_000);
    try f.reply("git.changes.pr_message", .{ .title = "Add dark mode", .body = "Adds a toggle.\n", .provider = "codex", .model = "fast" });
    view = try prView(&f);
    try eql("Add dark mode\n\nAdds a toggle.", p.s(view, "suggestion"));
    try eql("model", p.s(view, "suggestion_source"));
    try eql("codex \u{00B7} fast", p.s(view, "source_label"));
    try expect(!p.yes(p.get(view, "suggestion_explicit")));

    // The edited field wins; its first line is the title.
    const create_id = try f.intent("git_pr_create", .{ .text = "  Add dark mode\n\n\nAdds a toggle.\n- tokens\n", .draft = true });
    const create = try f.find("git.changes.pr_create");
    try expect(create.mutation and !create.retry_auth and create.timeout_ms == 120_000);
    const body = try f.params("git.changes.pr_create");
    try eql("Add dark mode", p.s(body, "title"));
    try eql("Adds a toggle.\n- tokens", p.s(body, "body"));
    try eql("/repo", p.s(body, "root"));
    try eql("thread", p.s(body, "local_thread_id"));
    try expect(p.yes(p.get(body, "draft")));
    view = try prView(&f);
    try eql("creating", p.s(view, "state"));
    try expect(!p.yes(p.get(view, "can_create")));
    const close_id = try f.intent("git_pr_close", .{});
    try eql("busy", (try f.receipt(close_id)).@"error".?.code);

    try f.reply("git.changes.pr_create", .{ .root = "/repo", .branch = "feature/x", .base = "main", .pull_request = .{ .number = 12, .url = "https://github.com/owner/repo/pull/12", .title = "Add dark mode", .draft = true } });
    try eql("succeeded", (try f.receipt(create_id)).state);
    view = try prView(&f);
    try eql("created", p.s(view, "state"));
    try eql("Opened draft pull request #12", p.s(view, "headline"));
    try eql("https://github.com/owner/repo/pull/12", p.s(p.get(p.get(view, "result"), "pull_request"), "url"));
    try expect(!p.yes(p.get(p.get(view, "result"), "existing")));
    // The header now opens it instead of offering Create.
    try eql("https://github.com/owner/repo/pull/12", p.s(try statusView(&f), "pull_request_url"));
    _ = try f.intent("git_pr_close", .{});
    try eql("idle", p.s(try prView(&f), "state"));
    try eql("https://github.com/owner/repo/pull/12", p.s(try statusView(&f), "pull_request_url"));
}

test "git pull request shows an open one, daemon errors verbatim and scope gates" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    _ = try f.intent("git_pr_prepare", .{ .workspace_id = "ws-1", .thread_id = "thread" });
    try expect(p.get(try f.params("git.changes.pr_prepare"), "root") == .null);
    var existing = prepared;
    existing.existing = .{ .number = 7, .url = "https://github.com/owner/repo/pull/7", .title = "Feature x" };
    try f.reply("git.changes.pr_prepare", existing);
    var view = try prView(&f);
    try eql("created", p.s(view, "state"));
    try eql("Pull request #7 is already open", p.s(view, "headline"));
    try expect(p.yes(p.get(p.get(view, "result"), "existing")));
    try expect(f.pending("git.changes.pr_message") == 0);

    const id = try f.intent("git_pr_prepare", .{ .workspace_id = "ws-1", .thread_id = "thread" });
    try fail(&f, "git.changes.pr_prepare", "gh_unauthenticated", "GitHub CLI is not signed in. Run `gh auth login`, then try again.\nignored second line");
    view = try prView(&f);
    try eql("failed", p.s(view, "state"));
    try eql("gh_unauthenticated", p.s(p.get(view, "error"), "code"));
    try eql("GitHub CLI is not signed in. Run `gh auth login`, then try again.", p.s(p.get(view, "error"), "message"));
    try eql("gh_unauthenticated", (try f.receipt(id)).@"error".?.code);
    const stale_create = try f.intent("git_pr_create", .{ .text = "Title" });
    try eql("invalid_state", (try f.receipt(stale_create)).@"error".?.code);
    try expect(f.pending("git.changes.pr_create") == 0);

    _ = try f.intent("git_pr_prepare", .{ .workspace_id = "ws-1", .thread_id = "thread" });
    try fail(&f, "git.changes.pr_prepare", "method_not_found", "Method not found");
    view = try prView(&f);
    try eql("unsupported", p.s(p.get(view, "error"), "code"));
    try expect(!p.yes(p.get(view, "supported")));

    // Monitor devices can prepare (repository:read) but never create.
    var monitor = try Fixture.init(&.{"repository:read"}, &.{});
    defer monitor.deinit();
    _ = try monitor.intent("git_pr_prepare", .{ .workspace_id = "ws-1", .thread_id = "thread" });
    try monitor.reply("git.changes.pr_prepare", prepared);
    try expect(!p.yes(p.get(try prView(&monitor), "can_create")));
    const denied = try monitor.intent("git_pr_create", .{ .text = "Title" });
    try eql("scope_denied", (try monitor.receipt(denied)).@"error".?.code);
    try expect(monitor.pending("git.changes.pr_create") == 0);
}

test "git pull request blank create waits for the text, validates, and re-checks an uncertain create" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    _ = try f.intent("git_pr_prepare", .{ .workspace_id = "ws-1", .thread_id = "thread" });
    try f.reply("git.changes.pr_prepare", prepared);
    const too_long = try f.intent("git_pr_create", .{ .text = &@as([257]u8, @splat('x')) });
    try eql("invalid_title", (try f.receipt(too_long)).@"error".?.code);
    try expect(f.pending("git.changes.pr_create") == 0);

    // A blank field while the model writes: the create waits for its text.
    const id = try f.intent("git_pr_create", .{ .text = " \n", .draft = false });
    try eql("pending", (try f.receipt(id)).state);
    try expect(f.pending("git.changes.pr_create") == 0);
    try expect(!p.yes(p.get(try prView(&f), "can_create")));
    try f.reply("git.changes.pr_message", .{ .title = "Add dark mode", .body = "", .provider = "claude", .model = "" });
    try eql("Add dark mode", p.s(try f.params("git.changes.pr_create"), "title"));
    try eql("", p.s(try f.params("git.changes.pr_create"), "body"));
    try eql("creating", p.s(try prView(&f), "state"));

    // The response is lost: never replay the create; ask whether it opened.
    const call = try f.find("git.changes.pr_create");
    _ = try f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = @as(?u16, null), .headers = .{}, .body_base64 = @as(?[]const u8, null), .@"error" = .{ .kind = "network", .code = "reset" } });
    try eql("uncertain", (try f.receipt(id)).state);
    try expect(f.pending("git.changes.pr_create") == 0);
    try eql("/repo", p.s(try f.params("git.changes.pr_prepare"), "root"));
    var existing = prepared;
    existing.existing = .{ .number = 9, .url = "https://github.com/owner/repo/pull/9" };
    try f.reply("git.changes.pr_prepare", existing);
    try eql("Pull request #9 is already open", p.s(try prView(&f), "headline"));

    // A failed create keeps the flow ready with the daemon's message.
    _ = try f.intent("git_pr_prepare", .{ .workspace_id = "ws-1", .thread_id = "thread" });
    try f.reply("git.changes.pr_prepare", prepared);
    try fail(&f, "git.changes.pr_message", "gh_failed", "no model");
    try eql("From commits \u{00B7} couldn't write one", p.s(try prView(&f), "source_label"));
    try expect(p.get(try prView(&f), "error") == .null);
    _ = try f.intent("git_pr_create", .{ .text = "" });
    try eql("Feature x", p.s(try f.params("git.changes.pr_create"), "title"));
    try fail(&f, "git.changes.pr_create", "not_pushed", "Push feature/x first: 1 commit is not on GitHub yet.");
    const view = try prView(&f);
    try eql("ready", p.s(view, "state"));
    try eql("Push feature/x first: 1 commit is not on GitHub yet.", p.s(p.get(view, "error"), "message"));
}

test "git push to a GitHub feature branch offers a pull request" {
    {
        var f = try Fixture.init(all_scopes, &.{});
        defer f.deinit();
        var unpushed = feature_status;
        unpushed.ahead = 1;
        try status(&f, unpushed);
        _ = try f.intent("git_push", .{ .workspace_id = "ws-1", .root = "/repo" });
        try f.reply("git.changes.push", .{ .root = "/repo", .push = "pushed" });
        try eql("/repo", p.s(try f.view(), "pull_request_root"));
    }
    var main = feature_status;
    main.branch = "main";
    main.is_default_branch = true;
    // A commit pushed to the default branch offers nothing; onto a new branch it does.
    for ([_]bool{ false, true }) |new_branch| {
        var f = try Fixture.init(all_scopes, &.{});
        defer f.deinit();
        try status(&f, main);
        try loaded(&f);
        _ = try f.intent("git_commit", .{ .review_id = "review-1", .message = "Fixture", .selections = selection, .push = true, .new_branch = new_branch });
        try f.reply("git.changes.commit", .{ .workspace_id = "ws-1", .local_thread_id = "thread", .files = 1, .repos = .{.{ .root = "/repo", .commit = "abc", .short_commit = "abc", .subject = "Fixture", .files = 1, .branch = if (new_branch) "feature/new" else "main", .branch_created = new_branch, .push = "pushed" }} });
        const offer = p.get(try f.view(), "pull_request_root");
        if (new_branch) try eql("/repo", offer.string) else try expect(offer == .null);
    }
}

test "git pull request eligibility and text helpers match desktop" {
    try expect(g.prEligible(feature_status));
    try eql("/repo", g.prCandidate(&.{ .{ .root = "/l", .name = "l", .branch = "main", .is_default_branch = true, .github = true }, feature_status }).?.root);
    var repo = feature_status;
    repo.github = false;
    try expect(!g.prEligible(repo));
    repo = feature_status;
    repo.ahead = 1;
    try expect(!g.prEligible(repo));
    repo = feature_status;
    repo.upstream = null;
    try expect(!g.prEligible(repo));
    repo = feature_status;
    repo.ahead_of_default = 0;
    try expect(!g.prEligible(repo));
    repo = feature_status;
    repo.ahead_of_default = null;
    try expect(!g.prEligible(repo));
    try expect(g.prOfferAfterPush(feature_status, "feature/x", false));
    const main: g.m.RepoStatus = .{ .root = "/w", .name = "w", .branch = "main", .default_branch = "main", .is_default_branch = true, .has_remote = true, .github = true };
    try expect(!g.prOfferAfterPush(main, "main", false));
    try expect(g.prOfferAfterPush(main, "feature/new", true));
    try expect(!g.prOfferAfterPush(null, "feature/x", false));

    const text = g.splitPrText("  Add dark mode\n\n\nAdds a toggle.\n- tokens\n");
    try eql("Add dark mode", text.title);
    try eql("Adds a toggle.\n- tokens", text.body);
    try eql("", g.splitPrText(" \n ").title);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try eql("Add dark mode\n\nAdds a toggle.", try g.joinPrText(arena.allocator(), "Add dark mode", "Adds a toggle.\n"));
    try eql("Fix typo", try g.joinPrText(arena.allocator(), " Fix typo ", "  "));
    try eql("Opened pull request #12", try g.prOutcomeTitle(arena.allocator(), .{ .number = 12, .url = "u" }, false));
}

test "git commit and push clear expired retained mutations" {
    // 1) An expired retained commit is cleared by retryRetained so a new commit is not blocked.
    {
        var f = try Fixture.init(all_scopes, &.{});
        defer f.deinit();
        try loaded(&f);
        const first = try f.intent("git_commit", .{ .review_id = "review-1", .message = "Fixture", .selections = selection, .push = false });
        const call = try f.find("git.changes.commit");
        _ = try f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = @as(?u16, null), .headers = .{}, .body_base64 = @as(?[]const u8, null), .@"error" = .{ .kind = "network", .code = "reset" } });
        try eql("uncertain", (try f.receipt(first)).state);
        f.now += 3_600_000;
        try retryTick(&f);
        try eql("retry_expired", p.s(p.get(try f.view(), "error"), "code"));
        const second = try f.intent("git_commit", .{ .review_id = "review-1", .message = "Retry fresh", .selections = selection, .push = false });
        try eql("pending", (try f.receipt(second)).state);
        try expect(f.pending("git.changes.commit") == 1);
    }
    // 2) An expired retained push is cleared directly by a new git_push without requiring review_open.
    {
        var f = try Fixture.init(all_scopes, &.{});
        defer f.deinit();
        var unpushed = feature_status;
        unpushed.ahead = 1;
        try status(&f, unpushed);
        const first = try f.intent("git_push", .{ .workspace_id = "ws-1", .root = "/repo" });
        const call = try f.find("git.changes.push");
        _ = try f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = @as(?u16, null), .headers = .{}, .body_base64 = @as(?[]const u8, null), .@"error" = .{ .kind = "network", .code = "reset" } });
        try eql("uncertain", (try f.receipt(first)).state);
        f.now += 600_001;
        const second = try f.intent("git_push", .{ .workspace_id = "ws-1", .root = "/repo" });
        try eql("pending", (try f.receipt(second)).state);
        try expect(f.pending("git.changes.push") == 1);
    }
}

test "closing or re-preparing a pull request settles a queued blank create receipt" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();

    // Closing while a blank create waits for pr_message fails the queued receipt as cancelled.
    _ = try f.intent("git_pr_prepare", .{ .workspace_id = "ws-1", .thread_id = "thread" });
    try f.reply("git.changes.pr_prepare", prepared);
    const queued_close = try f.intent("git_pr_create", .{ .text = "  ", .draft = false });
    try eql("pending", (try f.receipt(queued_close)).state);
    _ = try f.intent("git_pr_close", .{});
    const close_op = try f.receipt(queued_close);
    try eql("failed", close_op.state);
    try eql("cancelled", close_op.@"error".?.code);

    // Re-preparing while a blank create waits for pr_message fails the queued receipt as superseded.
    _ = try f.intent("git_pr_prepare", .{ .workspace_id = "ws-1", .thread_id = "thread" });
    try f.reply("git.changes.pr_prepare", prepared);
    const queued_reprepare = try f.intent("git_pr_create", .{ .text = "", .draft = true });
    try eql("pending", (try f.receipt(queued_reprepare)).state);
    _ = try f.intent("git_pr_prepare", .{ .workspace_id = "ws-1", .thread_id = "thread" });
    const reprepare_op = try f.receipt(queued_reprepare);
    try eql("failed", reprepare_op.state);
    try eql("superseded", reprepare_op.@"error".?.code);
}
