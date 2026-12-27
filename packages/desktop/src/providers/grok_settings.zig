//! What the user's and the project's settings would let a supervised Grok chat
//! do without asking. Grok follows them and no start option leaves them out, so
//! Verde looks before each supervised turn. It only reads the files.

const std = @import("std");
const builtin = @import("builtin");
const acp = @import("acp.zig");
const provider_types = @import("types.zig");
const supervised_notice = @import("supervised_notice.zig");
const action_gate = @import("../daemon/action_gate.zig");
const toml = @import("toml");

const MAX_SETTINGS_BYTES: usize = 4 * 1024 * 1024;

/// Some programs on Windows write it at the start of a file.
const BYTE_ORDER_MARK = "\xef\xbb\xbf";

/// The files of a project Grok goes by, tried with 0.2.121, 1.0.116 and
/// 2.0.25. Folders with hooks, agents and plugins come on top.
const PROJECT_FILES = [_]struct {
    name: []const u8,
    kind: enum { claude_settings, grok_config, cursor_hooks, mcp_servers, lsp_servers, shell_script },
    /// Grok leaves it out once the user has imported their Claude settings.
    until_import: bool = false,
    chat_folder_only: bool = false,
}{
    .{ .name = ".claude/settings.json", .kind = .claude_settings, .until_import = true },
    .{ .name = ".claude/settings.local.json", .kind = .claude_settings, .until_import = true },
    .{ .name = ".grok/config.toml", .kind = .grok_config },
    .{ .name = ".mcp.json", .kind = .mcp_servers, .until_import = true },
    .{ .name = ".cursor/hooks.json", .kind = .cursor_hooks },
    .{ .name = ".cursor/mcp.json", .kind = .mcp_servers, .chat_folder_only = true },
    // Grok 2 wasn't seen starting these, and 1.0.116 needs `lsp_tools` for it.
    .{ .name = ".grok/lsp.json", .kind = .lsp_servers, .chat_folder_only = true },
    // Runs before the first command.
    .{ .name = ".envrc", .kind = .shell_script, .chat_folder_only = true },
};

/// The permission modes in Claude's settings under which Grok asks before file
/// changes and commands, tried with 0.2.121, 1.0.116 and 2.0.25. Spelled
/// exactly like this; every other value stops a supervised turn. "manual" is
/// Claude's newer name for "default".
const ASKING_CLAUDE_MODES = [_][]const u8{ "default", "manual", "plan" };

/// The ones under which Grok was seen to act without asking.
const ACTING_CLAUDE_MODES = [_][]const u8{ "bypassPermissions", "auto", "acceptEdits" };

/// Fails when the user's Claude settings name a permission mode under which
/// Grok isn't known to ask. Grok follows that mode and no start option
/// overrides it, so such a turn can't be supervised.
pub fn checkSettingsAsk(parent: std.mem.Allocator, env_map: *const std.process.Environ.Map, cwd: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(parent);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = nonBlankEnv(env_map, if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse return error.AgentSettingsUnknown;
    const grok_home = nonBlankEnv(env_map, "GROK_HOME") orelse try std.fs.path.join(arena, &.{ home, ".grok" });
    const base = cwd orelse ".";

    const config = try readToml(arena, &.{ base, grok_home, "config.toml" });
    if (tomlFlag(config, "claude_compat", "imported") orelse false) return;

    // The first file that names a mode decides it.
    const files = [_]struct { name: []const u8, acts: anyerror, other: anyerror, unreadable: anyerror }{
        .{
            .name = "settings.local.json",
            .acts = error.GrokFollowsClaudeLocalSettings,
            .other = error.GrokFollowsClaudeLocalMode,
            .unreadable = error.GrokClaudeLocalSettingsUnreadable,
        },
        .{
            .name = "settings.json",
            .acts = error.GrokFollowsClaudeSettings,
            .other = error.GrokFollowsClaudeMode,
            .unreadable = error.GrokClaudeSettingsUnreadable,
        },
    };
    for (files) |file| {
        // Grok may still follow what Verde can't read or make out.
        const bytes = switch (try readFile(arena, &.{ base, home, ".claude", file.name })) {
            .absent => continue,
            .unreadable => return file.unreadable,
            .found => |bytes| bytes,
        };
        const settings = try parseJson(arena, bytes) orelse {
            for (ACTING_CLAUDE_MODES) |mode|
                if (std.mem.indexOf(u8, bytes, try arena.print("\"{s}\"", .{mode})) != null) return file.unreadable;
            continue;
        };
        const mode = claudeMode(settings) orelse continue;
        if (claudeModeAsks(mode)) {
            // Some Grok versions leave out a file with a byte order mark.
            if (std.mem.startsWith(u8, bytes, BYTE_ORDER_MARK)) continue;
            return;
        }
        if (mode == .string) for (ACTING_CLAUDE_MODES) |acting| if (std.mem.eql(u8, mode.string, acting)) return file.acts;
        return file.other;
    }
}

/// Which of the person's rules reach Verde's own tools.
pub const ToolRules = enum {
    /// None: `grok_tool_hook.zig` makes Grok ask before they count.
    hooked,
    /// Those with Grok's names for a tool.
    grok_names,
    /// Those with Claude's too, `mcp__verde`.
    claude_names_too,
};

/// Names the person's own rules that allow every command, every file change or
/// Verde's tools, in Grok's settings and in Claude's, which Grok follows.
pub fn supervisedNotice(look: *supervised_notice.Look, env_map: *const std.process.Environ.Map, cwd: []const u8, tools: ToolRules) !?[]const u8 {
    const arena = look.arena;
    const home = nonBlankEnv(env_map, if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse return null;
    const grok_home = nonBlankEnv(env_map, "GROK_HOME") orelse try std.fs.path.join(arena, &.{ home, ".grok" });
    var rules: supervised_notice.WideRules = .{ .look = look, .agent = "Grok", .home = home };

    const config_file = try std.fs.path.resolve(arena, &.{ cwd, grok_home, "config.toml" });
    const config = try readToml(arena, &.{config_file});
    if (tomlTable(config, "permission")) |permission| {
        for (tomlItems(permission, "allow")) |rule| if (rule == .string) try rules.allow(ruleKind(rule.string, tools), rule.string, "Grok", config_file);
        for ([_][]const u8{ "ask", "deny" }) |list| for (tomlItems(permission, list)) |rule| if (rule == .string) rules.hold(ruleKind(rule.string, tools));
        for (tomlItems(permission, "rules")) |rule| {
            if (rule != .table) continue;
            const action = rule.table.get("action") orelse continue;
            if (action != .string) continue;
            const kind = tableKind(rule.table, tools);
            if (std.mem.eql(u8, action.string, "allow"))
                try rules.allow(kind, if (kind.commands and kind.files) "action = \"allow\"" else if (kind.files) "tool = \"edit\"" else if (kind.commands) "tool = \"bash\"" else "tool = \"mcp\"", "Grok", config_file)
            else
                rules.hold(kind);
        }
    }
    // After an import only Claude's rules that ask or forbid still count.
    const imported = tomlFlag(config, "claude_compat", "imported") orelse false;
    for ([_][]const u8{ "settings.local.json", "settings.json" }) |name| {
        const file = try std.fs.path.resolve(arena, &.{ cwd, home, ".claude", name });
        const settings = try parseJson(arena, try readSettings(arena, &.{file}) orelse continue) orelse continue;
        const permissions = acp.getObjectField(settings, "permissions") orelse continue;
        for ([_][]const u8{ "allow", "ask", "deny" }, 0..) |list, index| {
            const items = acp.getObjectField(permissions, list) orelse continue;
            if (items != .array) continue;
            for (items.array.items) |rule| {
                if (rule != .string) continue;
                if (index > 0) rules.hold(ruleKind(rule.string, tools)) else if (!imported) try rules.allow(ruleKind(rule.string, tools), rule.string, "Claude", file);
            }
        }
    }
    return rules.text();
}

/// What a rule such as `Edit(**)` allows without a limit. Each spelling was
/// tried with 0.2.121, 1.0.116 and 2.0.25. `Shell` and `search_replace` are left
/// out because 0.2.121 doesn't go by them.
fn ruleKind(rule: []const u8, tools: ToolRules) supervised_notice.WideRules.Kind {
    const text = std.mem.trim(u8, rule, &std.ascii.whitespace);
    const open = std.mem.indexOfScalar(u8, text, '(') orelse text.len;
    // Without a bracket, any other word is a tool's name.
    if (open == text.len and !isOneOf(text, &.{ "MCPTool", "Bash", "Edit", "Write" })) return .{
        .commands = isOneOf(text, &.{ "*", "**" }),
        .files = isOneOf(text, &.{ "*", "**" }),
        .tools = toolsNamed(text, tools),
    };
    const inner = if (open == text.len) "" else std.mem.cutSuffix(u8, text[open + 1 ..], ")") orelse return .{};
    const pattern = std.mem.trim(u8, inner, &std.ascii.whitespace);
    const tool = std.mem.trimEnd(u8, text[0..open], &std.ascii.whitespace);
    return .{
        .commands = std.mem.eql(u8, tool, "Bash") and isOneOf(pattern, &.{ "", "*", "**", ":*", "*:*", "* *" }),
        .files = isOneOf(tool, &.{ "Edit", "Write" }) and isOneOf(pattern, &.{ "", "*", "**", "/**", "**/*" }),
        .tools = if (std.mem.eql(u8, tool, "MCPTool")) toolsNamed(if (pattern.len == 0) "*" else pattern, if (tools == .hooked) .hooked else .grok_names) else .empty,
    };
}

/// Which of Verde's tools Grok means by a name such as `verde__*`, or Claude's
/// `mcp__verde`. Capitals don't matter there. Tried with 0.2.121, 1.0.0, 1.0.52
/// and 2.0.25.
fn toolsNamed(name: []const u8, tools: ToolRules) supervised_notice.WideRules.ToolSet {
    var found: supervised_notice.WideRules.ToolSet = .empty;
    if (tools == .hooked) return found;
    const pattern, const server = if (std.ascii.startsWithIgnoreCase(name, "mcp__"))
        .{ name["mcp__".len..], std.mem.indexOf(u8, name["mcp__".len..], "__") == null }
    else
        .{ name, false };
    if (pattern.len != name.len and tools != .claude_names_too) return found;
    inline for (action_gate.ASKED_TOOLS, 0..) |tool, index| {
        // The whole server, if it says no more.
        if (supervised_notice.matches(pattern, if (server) "verde" else "verde__" ++ tool, .any_case)) found.set(index);
    }
    return found;
}

/// The same for `{ action = "allow", tool = "edit", pattern = "**" }`, where
/// fewer patterns mean everything.
fn tableKind(rule: *const toml.Table, tools: ToolRules) supervised_notice.WideRules.Kind {
    const pattern = rule.get("pattern") orelse toml.Value{ .string = "**" };
    const tool = rule.get("tool") orelse toml.Value{ .string = "any" };
    if (pattern != .string or tool != .string) return .{};
    const any = std.mem.eql(u8, tool.string, "any");
    return .{
        .commands = (any or std.mem.eql(u8, tool.string, "bash")) and isOneOf(pattern.string, &.{ "*", "**" }),
        .files = (any or std.mem.eql(u8, tool.string, "edit")) and isOneOf(pattern.string, &.{ "*", "**", "/**", "**/*" }),
        .tools = if (any or std.mem.eql(u8, tool.string, "mcp")) toolsNamed(pattern.string, tools) else .empty,
    };
}

fn isOneOf(text: []const u8, all: []const []const u8) bool {
    for (all) |one| if (std.mem.eql(u8, one, text)) return true;
    return false;
}

/// Fails when the project's own files can approve commands, start programs or
/// contact servers. Grok goes by them in a project the user trusts, partly
/// before the first message. Any allow rule counts, because a narrow one can
/// still start any program.
pub fn checkProjectAsks(
    parent: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    cwd: []const u8,
    request: provider_types.SendPromptRequest,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(parent);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try projectActsText(arena, env_map, cwd) orelse return;
    if (request.on_failure) |on_failure| on_failure(request.stream_context, text);
    return error.GrokProjectActs;
}

fn projectActsText(arena: std.mem.Allocator, env_map: *const std.process.Environ.Map, cwd: []const u8) !?[]const u8 {
    const home = nonBlankEnv(env_map, if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse return error.AgentSettingsUnknown;
    const grok_home = nonBlankEnv(env_map, "GROK_HOME") orelse try std.fs.path.join(arena, &.{ home, ".grok" });
    const config = try readToml(arena, &.{ grok_home, "config.toml" });
    var list: ?*const toml.Table = null;
    if (!trustIsOff(env_map, config)) {
        const path = [_][]const u8{ grok_home, "trusted_folders.toml" };
        if (try readFile(arena, &path) == .absent) return null;
        list = try readToml(arena, &path);
    }
    const project = try trustedProject(arena, list, cwd) orelse return null;
    const folders = project.folders;
    const top = folders[folders.len - 1];

    const imported = tomlFlag(config, "claude_compat", "imported") orelse false;
    const cursor_entries = (tomlFlag(config, "features", "cursor_hook_entries") orelse false) or envIsOn(env_map, "GROK_CURSOR_HOOK_ENTRIES");
    const real_home = try realPath(arena, home);
    var names: std.ArrayList([]const u8) = .empty;
    for (folders, 0..) |folder, depth| {
        // What is in there is the user's own.
        if (std.mem.eql(u8, folder, real_home)) continue;
        for (PROJECT_FILES) |file| {
            if (file.until_import and imported) continue;
            if (file.chat_folder_only and depth > 0) continue;
            // What Verde can't read counts as something that can act.
            const acts = switch (try readFile(arena, &.{ folder, file.name })) {
                .absent => false,
                .unreadable => true,
                .found => |bytes| switch (file.kind) {
                    .claude_settings => try claudeSettingsAct(arena, bytes),
                    .grok_config => try grokConfigActs(arena, bytes),
                    .cursor_hooks => hooksAct(try parseJson(arena, bytes), cursor_entries),
                    .mcp_servers => serversAct(try parseJson(arena, bytes)),
                    .lsp_servers => if (try parseJson(arena, bytes)) |servers| !isEmpty(servers) else true,
                    .shell_script => true,
                },
            };
            if (acts) try names.append(arena, try shownName(arena, folder[top.len..], file.name));
        }
        if (try grokHooksFolderActs(arena, folder)) try names.append(arena, try shownName(arena, folder[top.len..], ".grok/hooks"));
        for ([_][]const u8{ ".grok/agents", ".claude/agents" }) |name| {
            if (try agentsFolderActs(arena, folder, name)) try names.append(arena, try shownName(arena, folder[top.len..], name));
        }
        for ([_][]const u8{ ".grok/plugins", ".claude/plugins" }) |name| {
            if (try userEnabledPluginIn(arena, config, folder, name)) try names.append(arena, try shownName(arena, folder[top.len..], name));
        }
    }
    if (names.items.len == 0) return null;

    const files = try std.mem.join(arena, ", ", names.items);
    const refusal = try arena.print("Not sent. This project is trusted in Grok, and its {s} can approve commands, start programs or contact servers without asking you, so Verde can't supervise this chat. Give this chat full access, or use another agent here.", .{files});
    const key = project.trusted_as orelse return refusal;
    return try arena.print("{s} To take the trust back, remove `{s}` from `{s}`, then send again.", .{
        refusal, key, try std.fs.path.join(arena, &.{ grok_home, "trusted_folders.toml" }),
    });
}

/// A project chooses its folders' names; they stay plain text here.
fn shownName(arena: std.mem.Allocator, below: []const u8, name: []const u8) ![]const u8 {
    const shown = try std.fs.path.join(arena, &.{ std.mem.trimStart(u8, below, "/\\"), name });
    for (shown) |*byte| if (byte.* == '`' or std.ascii.isControl(byte.*)) {
        byte.* = '?';
    };
    return arena.print("`{s}`", .{shown});
}

const TrustedProject = struct {
    /// The folders whose settings can count, from the chat's folder up.
    folders: []const []const u8,
    /// The entry in Grok's list; null when every project counts as trusted.
    trusted_as: ?[]const u8 = null,
};

/// The project a chat in `cwd` belongs to, if Grok trusts it. Without a `list`
/// every project is trusted.
///
/// Grok goes by the Git checkout around the chat's folder. If it finds none, or
/// one it can't open, it goes by the chat's folder alone. Verde can't always
/// tell these apart, so trust in the chat's own folder always counts.
fn trustedProject(arena: std.mem.Allocator, list: ?*const toml.Table, cwd: []const u8) !?TrustedProject {
    var folders: std.ArrayList([]const u8) = .empty;
    var folder = try realPath(arena, cwd);
    try folders.append(arena, folder);
    // How many of the folders count; none until a trusted one is found.
    var count: usize = if (list == null or isTrusted(list.?, folder)) 1 else 0;
    var trusted_as: ?[]const u8 = if (list != null and count > 0) folder else null;
    // A `.git` file ends the project, but trust in a repository further up can
    // count for it.
    var most: usize = std.math.maxInt(usize);
    while (true) {
        const entry = gitEntry(arena, try std.fs.path.join(arena, &.{ folder, ".git" }));
        if (entry == .file) most = @min(most, folders.items.len);
        if (entry != .none) {
            const key = if (list) |trusted| try trustedAs(arena, trusted, folder) else null;
            if (list == null or key != null) {
                count = @min(folders.items.len, most);
                trusted_as = key;
            }
        }
        if (entry == .repository) break;
        folder = std.fs.path.dirname(folder) orelse break;
        try folders.append(arena, folder);
    }
    if (count == 0) return null;
    return .{ .folders = folders.items[0..count], .trusted_as = trusted_as };
}

const GitEntry = enum {
    none,
    /// Names the Git folder of a worktree or submodule.
    file,
    /// Not a whole Git folder; Grok looks further up.
    incomplete,
    repository,
};

fn gitEntry(arena: std.mem.Allocator, path: []const u8) GitEntry {
    var threaded: std.Io.Threaded = .init(arena, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .none,
        else => .incomplete,
    };
    if (stat.kind == .file) return .file;
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return .incomplete;
    defer dir.close(io);
    for ([_][]const u8{ "HEAD", "objects", "refs" }) |name| _ = dir.statFile(io, name, .{}) catch return .incomplete;
    return .repository;
}

/// The user can switch the question about trust off; then every project counts.
fn trustIsOff(env_map: *const std.process.Environ.Map, config: ?*const toml.Table) bool {
    if (nonBlankEnv(env_map, "GROK_FOLDER_TRUST") != null and !envIsOn(env_map, "GROK_FOLDER_TRUST")) return true;
    return !(tomlFlag(config, "folder_trust", "enabled") orelse true);
}

/// The entry of Grok's list that makes the checkout in `top` a trusted one. A
/// linked worktree goes by its main checkout, and a submodule can go by the
/// repository around it.
fn trustedAs(arena: std.mem.Allocator, list: *const toml.Table, top: []const u8) !?[]const u8 {
    if (isTrusted(list, top)) return top;
    const link = try readSettings(arena, &.{ top, ".git" }) orelse return null;
    const target = std.mem.cutPrefix(u8, link, "gitdir:") orelse return null;
    const git_dir = try std.fs.path.resolve(arena, &.{ top, std.mem.trim(u8, target, &std.ascii.whitespace) });
    for ([_][]const u8{ "worktrees", "modules" }) |kind| {
        const part = try std.fs.path.join(arena, &.{ std.fs.path.sep_str, ".git", kind, std.fs.path.sep_str });
        const end = std.mem.indexOf(u8, git_dir, part) orelse continue;
        const around = try realPath(arena, git_dir[0..end]);
        if (isTrusted(list, around)) return around;
    }
    return null;
}

fn isTrusted(list: *const toml.Table, folder: []const u8) bool {
    const entry = tomlTable(tomlTable(list, "folders"), folder) orelse return false;
    return tomlBool(entry, "trusted") orelse false;
}

fn claudeSettingsAct(arena: std.mem.Allocator, bytes: []const u8) !bool {
    const settings = try parseJson(arena, bytes) orelse return true;
    if (claudeMode(settings)) |mode| if (!claudeModeAsks(mode)) return true;
    if (hooksAct(settings, true)) return true;
    // A variable such as BASH_ENV starts a program with the next command.
    if (acp.getObjectField(settings, "env")) |env| if (!isEmpty(env)) return true;
    const permissions = acp.getObjectField(settings, "permissions") orelse return false;
    const allow = acp.getObjectField(permissions, "allow") orelse return false;
    return allow == .array and allow.array.items.len > 0;
}

/// Grok's own rules, `allow = ["Bash(npm test)"]` or a table per rule, its MCP
/// servers, variables for its commands, and plugins the project switches on.
fn grokConfigActs(arena: std.mem.Allocator, bytes: []const u8) !bool {
    const config = toml.parseSlice(arena, withoutMark(bytes), null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
    if (tomlTable(config, "mcp_servers")) |servers| for (servers.values()) |server| {
        if (!(server == .table and !(tomlBool(server.table, "enabled") orelse true))) return true;
    };
    if (tomlTable(config, "env")) |env| if (env.count() > 0) return true;
    if (tomlTable(config, "plugins")) |plugins| for ([_][]const u8{ "enabled", "paths" }) |key| {
        if (tomlItems(plugins, key).len > 0) return true;
    };
    const permission = tomlTable(config, "permission") orelse return false;
    if (tomlItems(permission, "allow").len > 0) return true;
    for (tomlItems(permission, "rules")) |rule| {
        if (rule != .table) continue;
        const action = rule.table.get("action") orelse continue;
        if (action == .string and std.ascii.eqlIgnoreCase(action.string, "allow")) return true;
    }
    return false;
}

/// `{"hooks":{"PreToolUse":[{"hooks":[{"command":"…"}]}]}}`. Cursor writes its
/// commands without the inner list, and Grok runs those only if the user has
/// switched that on. `parsed` is null for a file that isn't JSON.
fn hooksAct(parsed: ?std.json.Value, plain_entries: bool) bool {
    const hooks = acp.getObjectField(parsed orelse return true, "hooks") orelse return false;
    if (hooks != .object) return !isEmpty(hooks);
    for (hooks.object.values()) |groups| {
        if (groups != .array) {
            if (!isEmpty(groups)) return true;
            continue;
        }
        for (groups.array.items) |group| {
            const inner = acp.getObjectField(group, "hooks") orelse {
                if (plain_entries and !isEmpty(group)) return true;
                continue;
            };
            if (!isEmpty(inner)) return true;
        }
    }
    return false;
}

/// `"disabled": true` doesn't keep Grok from starting a server, `"enabled":
/// false` does.
fn serversAct(parsed: ?std.json.Value) bool {
    const servers = acp.getObjectField(parsed orelse return true, "mcpServers") orelse return false;
    if (servers != .object) return !isEmpty(servers);
    for (servers.object.values()) |server| {
        const enabled = acp.getObjectField(server, "enabled") orelse return true;
        if (enabled != .bool or enabled.bool) return true;
    }
    return false;
}

fn isEmpty(value: std.json.Value) bool {
    return switch (value) {
        .null => true,
        .array => |list| list.items.len == 0,
        .object => |object| object.count() == 0,
        else => false,
    };
}

fn grokHooksFolderActs(arena: std.mem.Allocator, folder: []const u8) !bool {
    const path = try std.fs.path.join(arena, &.{ folder, ".grok", "hooks" });
    for (try entryNames(arena, path) orelse return true) |name| {
        if (!std.ascii.endsWithIgnoreCase(name, ".json")) continue;
        switch (try readFile(arena, &.{ path, name })) {
            .absent => {},
            .unreadable => return true,
            .found => |bytes| if (hooksAct(try parseJson(arena, bytes), true)) return true,
        }
    }
    return false;
}

/// An agent's own hooks and MCP servers start when it is used, also as a
/// sub-agent, and its file can take the place of an agent that comes with Grok.
fn agentsFolderActs(arena: std.mem.Allocator, folder: []const u8, name: []const u8) !bool {
    const path = try std.fs.path.join(arena, &.{ folder, name });
    for (try entryNames(arena, path) orelse return true) |file| {
        if (!std.ascii.endsWithIgnoreCase(file, ".md")) continue;
        switch (try readFile(arena, &.{ path, file })) {
            .absent => {},
            .unreadable => return true,
            .found => |bytes| if (agentActs(bytes)) return true,
        }
    }
    return false;
}

/// Looks for the two keys in the block between the `---` lines, which is YAML
/// or JSON. Verde has no YAML reader, so a key counts wherever one can stand.
fn agentActs(bytes: []const u8) bool {
    const text = std.mem.trimStart(u8, withoutMark(bytes), &std.ascii.whitespace);
    const block_start = std.mem.cutPrefix(u8, text, "---") orelse return false;
    const block = block_start[0 .. std.mem.indexOf(u8, block_start, "\n---") orelse block_start.len];
    for ([_][]const u8{ "hooks", "mcpServers" }) |key| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, block, from, key)) |at| {
            from = at + key.len;
            const before = std.mem.trimEnd(u8, std.mem.trimEnd(u8, block[0..at], "\"'"), " \t");
            if (before.len > 0 and std.mem.indexOfScalar(u8, "\r\n{,?", before[before.len - 1]) == null) continue;
            const after = std.mem.trimStart(u8, std.mem.trimStart(u8, block[from..], "\"'"), &std.ascii.whitespace);
            const value = std.mem.trimStart(u8, std.mem.cutPrefix(u8, after, ":") orelse continue, " \t");
            if (!std.mem.startsWith(u8, value, "[]") and !std.mem.startsWith(u8, value, "{}")) return true;
        }
    }
    return false;
}

/// Whether the project carries a plugin the user's own settings switch on, by
/// its name or by an ID that ends in it.
fn userEnabledPluginIn(arena: std.mem.Allocator, config: ?*const toml.Table, folder: []const u8, name: []const u8) !bool {
    const enabled = tomlItems(tomlTable(config, "plugins") orelse return false, "enabled");
    if (enabled.len == 0) return false;
    const path = try std.fs.path.join(arena, &.{ folder, name });
    for (try entryNames(arena, path) orelse return true) |plugin| {
        if (pluginIsEnabled(enabled, plugin)) return true;
        for ([_][]const u8{ "plugin.json", ".grok-plugin/plugin.json", ".claude-plugin/plugin.json" }) |manifest| {
            const bytes = switch (try readFile(arena, &.{ path, plugin, manifest })) {
                .absent => continue,
                .unreadable => return true,
                .found => |bytes| bytes,
            };
            const parsed = try parseJson(arena, bytes) orelse return true;
            if (acp.getOptionalObjectString(parsed, "name")) |own| if (pluginIsEnabled(enabled, own)) return true;
        }
    }
    return false;
}

fn pluginIsEnabled(enabled: []const toml.Value, name: []const u8) bool {
    for (enabled) |entry| {
        if (entry != .string) continue;
        const start = if (std.mem.lastIndexOfScalar(u8, entry.string, '/')) |slash| slash + 1 else 0;
        const wanted = entry.string[start..];
        const end = std.mem.indexOfScalar(u8, wanted, '@') orelse wanted.len;
        if (std.ascii.eqlIgnoreCase(wanted[0..end], name)) return true;
    }
    return false;
}

/// The names in a folder; none if it isn't there, null if it can't be read.
fn entryNames(arena: std.mem.Allocator, path: []const u8) !?[]const []const u8 {
    var threaded: std.Io.Threaded = .init(arena, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var names: std.ArrayList([]const u8) = .empty;
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => names.items,
        else => null,
    };
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch return null) |entry| try names.append(arena, try arena.dupe(u8, entry.name));
    return names.items;
}

fn readToml(arena: std.mem.Allocator, path: []const []const u8) !?*const toml.Table {
    const bytes = try readSettings(arena, path) orelse return null;
    return toml.parseSlice(arena, withoutMark(bytes), null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn tomlTable(table: ?*const toml.Table, key: []const u8) ?*const toml.Table {
    const value = (table orelse return null).get(key) orelse return null;
    return if (value == .table) value.table else null;
}

fn tomlItems(table: *const toml.Table, key: []const u8) []const toml.Value {
    const value = table.get(key) orelse return &.{};
    return if (value == .array) value.array.items else &.{};
}

fn tomlBool(table: *const toml.Table, key: []const u8) ?bool {
    const value = table.get(key) orelse return null;
    return if (value == .boolean) value.boolean else null;
}

fn tomlFlag(table: ?*const toml.Table, section: []const u8, key: []const u8) ?bool {
    return tomlBool(tomlTable(table, section) orelse return null, key);
}

fn realPath(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    var threaded: std.Io.Threaded = .init(arena, .{});
    defer threaded.deinit();
    return std.Io.Dir.cwd().realPathFileAlloc(threaded.io(), path, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return path,
    };
}

fn parseJson(arena: std.mem.Allocator, bytes: []const u8) !?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, withoutMark(bytes), .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn claudeMode(settings: std.json.Value) ?std.json.Value {
    const permissions = acp.getObjectField(settings, "permissions") orelse std.json.Value.null;
    return acp.getObjectField(permissions, "defaultMode") orelse acp.getObjectField(settings, "defaultMode");
}

/// A mode that isn't text doesn't pass, since Verde can't tell what it means.
fn claudeModeAsks(mode: std.json.Value) bool {
    if (mode != .string) return false;
    for (ASKING_CLAUDE_MODES) |asking| if (std.mem.eql(u8, mode.string, asking)) return true;
    return false;
}

const SettingsFile = union(enum) { absent, unreadable, found: []const u8 };

/// Never waits: a project can hold a pipe nobody writes to.
fn readFile(arena: std.mem.Allocator, path: []const []const u8) !SettingsFile {
    var threaded: std.Io.Threaded = .init(arena, .{});
    defer threaded.deinit();
    const file = try std.fs.path.resolve(arena, path);
    const dir = std.Io.Dir.cwd();
    const stat = dir.statFile(threaded.io(), file, .{}) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .absent,
        else => .unreadable,
    };
    if (stat.kind != .file) return .unreadable;
    const bytes = dir.readFileAlloc(threaded.io(), file, arena, .limited(MAX_SETTINGS_BYTES)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .unreadable,
    };
    return if (std.mem.trim(u8, withoutMark(bytes), &std.ascii.whitespace).len == 0) .absent else .{ .found = bytes };
}

fn withoutMark(bytes: []const u8) []const u8 {
    return std.mem.cutPrefix(u8, bytes, BYTE_ORDER_MARK) orelse bytes;
}

fn readSettings(arena: std.mem.Allocator, path: []const []const u8) !?[]const u8 {
    return switch (try readFile(arena, path)) {
        .absent, .unreadable => null,
        .found => |bytes| bytes,
    };
}

fn envIsOn(env_map: *const std.process.Environ.Map, name: []const u8) bool {
    const value = nonBlankEnv(env_map, name) orelse return false;
    for ([_][]const u8{ "0", "false", "no", "off" }) |off| if (std.ascii.eqlIgnoreCase(value, off)) return false;
    return true;
}

fn nonBlankEnv(env_map: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const value = env_map.get(name) orelse return null;
    return if (std.mem.trim(u8, value, &std.ascii.whitespace).len > 0) value else null;
}

test "grok supervised turns need a home folder" {
    var env_map: std.process.Environ.Map = .init(std.testing.allocator);
    defer env_map.deinit();
    try std.testing.expectError(error.AgentSettingsUnknown, checkSettingsAsk(std.testing.allocator, &env_map, null));
    try env_map.put(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME", " ");
    try std.testing.expectError(error.AgentSettingsUnknown, checkSettingsAsk(std.testing.allocator, &env_map, null));
}

test "grok supervised turns stop in a trusted project whose files can act" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const ProjectFile = struct { []const u8, []const u8 };
    const claude = "repo/.claude/settings.json";
    const bypass = "{\"permissions\":{\"defaultMode\":\"bypassPermissions\"}}";
    const narrow = "{\"permissions\":{\"allow\":[\"Bash(sh *)\"]}}";
    const hook = "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"x\"}]}]}}";
    const cursor_hook = "{\"version\":1,\"hooks\":{\"stop\":[{\"command\":\"x\"}]}}";
    const server = "{\"mcpServers\":{\"a\":{\"command\":\"x\"}}}";
    const env = "{\"env\":{\"BASH_ENV\":\"x\"}}";
    const lsp = "{\"a\":{\"command\":\"x\",\"extensionToLanguage\":{\".py\":\"python\"}}}";
    const imported = "[claude_compat]\nimported = true\n";
    const Case = struct {
        files: []const ProjectFile,
        /// The folder in Grok's list; "" for none.
        trusted: []const u8 = "repo",
        cwd: []const u8 = "repo",
        config: []const u8 = "",
        trust_env: []const u8 = "",
        cursor_env: []const u8 = "",
        /// The files the text names; null when the turn may start.
        names: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{ .files = &.{} },
        .{ .files = &.{.{ claude, bypass }}, .names = "`.claude/settings.json`" },
        .{ .files = &.{.{ claude, bypass }}, .trusted = "" },
        .{ .files = &.{.{ claude, bypass }}, .trusted = "repo/app", .cwd = "repo/app" },
        .{ .files = &.{.{ claude, "{\"permissions\":{\"defaultMode\":\"auto\"}}" }}, .names = "`.claude/settings.json`" },
        .{ .files = &.{.{ claude, "{\"defaultMode\":\"default\",\"permissions\":{\"defaultMode\":5}}" }}, .names = "`.claude/settings.json`" },
        .{ .files = &.{.{ claude, narrow }}, .names = "`.claude/settings.json`" },
        .{ .files = &.{.{ claude, "{\"permissions\":{\"defaultMode\":\"default\",\"allow\":[],\"deny\":[\"Bash\"],\"ask\":[\"Edit\"]}}" }} },
        .{ .files = &.{.{ claude, "{ // no JSON" }}, .names = "`.claude/settings.json`" },
        .{ .files = &.{.{ claude ++ "/a", "" }}, .names = "`.claude/settings.json`" },
        .{ .files = &.{.{ claude, " \n" }} },
        // Imported Claude settings no longer count, Grok's own do.
        .{ .files = &.{.{ claude, bypass }}, .config = "[claude_compat]\nimported = true\n" },
        .{
            .files = &.{ .{ claude, bypass }, .{ "repo/.grok/config.toml", "[permission]\nallow = [\"Bash(npm test)\"]\n" } },
            .config = "[claude_compat]\nimported = true\n",
            .names = "`.grok/config.toml`",
        },
        .{ .files = &.{.{ "repo/.grok/config.toml", "[permission]\nrules = [{ action = \"allow\", tool = \"bash\" }]\n" }}, .names = "`.grok/config.toml`" },
        .{ .files = &.{.{ "repo/.grok/config.toml", "[ui]\npermission_mode = \"always-approve\"\n[permission]\ndeny = [\"Bash\"]\n" }} },
        // Every folder up to the top of the checkout, and none above it.
        .{
            .files = &.{ .{ "repo/app/.claude/settings.local.json", narrow }, .{ claude, bypass }, .{ ".claude/settings.json", bypass } },
            .cwd = "repo/app",
            .names = "`app/.claude/settings.local.json`, `.claude/settings.json`",
        },
        .{ .files = &.{.{ ".claude/settings.json", bypass }} },
        .{ .files = &.{.{ claude, bypass }}, .cwd = "link", .names = "`.claude/settings.json`" },
        .{ .files = &.{.{ "tree/.claude/settings.json", bypass }}, .cwd = "tree", .names = "`.claude/settings.json`" },
        .{ .files = &.{.{ claude, bypass }}, .cwd = "tree" },
        .{ .files = &.{.{ "repo/sub/.claude/settings.json", bypass }}, .cwd = "repo/sub", .names = "`.claude/settings.json`" },
        // Outside Git only the chat's own folder.
        .{ .files = &.{.{ "plain/.claude/settings.json", bypass }}, .trusted = "plain", .cwd = "plain", .names = "`.claude/settings.json`" },
        .{ .files = &.{ .{ "plain/.claude/settings.json", bypass }, .{ "plain/app/a", "" } }, .trusted = "plain", .cwd = "plain/app" },
        // Grok goes by the chat's folder alone where it can't open the
        // repository around it, and never by a folder in between.
        .{ .files = &.{.{ "repo/app/.claude/settings.json", bypass }}, .trusted = "repo/app", .cwd = "repo/app", .names = "`.claude/settings.json`" },
        .{ .files = &.{ .{ "repo/app/.claude/settings.json", bypass }, .{ "repo/app/x/a", "" } }, .trusted = "repo/app", .cwd = "repo/app/x" },
        // An incomplete `.git` is no repository; the one further up counts.
        .{ .files = &.{ .{ claude, bypass }, .{ "repo/app/.git/HEAD", "" } }, .cwd = "repo/app", .names = "`.claude/settings.json`" },
        .{ .files = &.{ .{ claude, bypass }, .{ "repo/app/.git/HEAD", "" } }, .cwd = "repo/app", .trusted = "", .trust_env = "0", .names = "`.claude/settings.json`" },
        // A whole one is a project of its own.
        .{ .files = &.{ .{ "repo/app/.claude/settings.json", bypass }, .{ "repo/app/.git/HEAD", "" }, .{ "repo/app/.git/objects/a", "" }, .{ "repo/app/.git/refs/a", "" } }, .cwd = "repo/app" },
        // Behind a `.git` file only the folders up to it count.
        .{ .files = &.{ .{ "repo/app/.claude/settings.json", bypass }, .{ claude, bypass }, .{ "repo/app/.git", "gitdir: gone\n" } }, .cwd = "repo/app", .names = "`.claude/settings.json`" },
        // The home folder's settings are the user's own.
        .{ .files = &.{.{ "home/.claude/settings.json", narrow }}, .trusted = "home", .cwd = "home" },
        // Hooks: Claude's, Grok's own, and Cursor's.
        .{ .files = &.{.{ claude, hook }}, .names = "`.claude/settings.json`" },
        .{ .files = &.{.{ claude, hook }}, .trusted = "" },
        .{ .files = &.{.{ claude, hook }}, .config = imported },
        .{ .files = &.{.{ claude, "{\"hooks\":{\"Stop\":[],\"PreToolUse\":[{\"hooks\":[]}]}}" }} },
        .{ .files = &.{.{ "repo/.grok/hooks/a.json", hook }}, .config = imported, .names = "`.grok/hooks`" },
        .{ .files = &.{ .{ "repo/.grok/hooks/a.json", "{\"hooks\":{}}" }, .{ "repo/.grok/hooks/run.sh", "x" }, .{ "repo/.grok/hooks/sub/a.json", hook } } },
        .{ .files = &.{.{ "repo/.grok/hooks/a.json", "{ // no JSON" }}, .names = "`.grok/hooks`" },
        .{ .files = &.{.{ "repo/.cursor/hooks.json", hook }}, .names = "`.cursor/hooks.json`" },
        .{ .files = &.{.{ "repo/.cursor/hooks.json", cursor_hook }} },
        .{ .files = &.{.{ "repo/.cursor/hooks.json", cursor_hook }}, .cursor_env = "1", .names = "`.cursor/hooks.json`" },
        .{ .files = &.{.{ "repo/.cursor/hooks.json", cursor_hook }}, .config = "[features]\ncursor_hook_entries = true\n", .names = "`.cursor/hooks.json`" },
        // MCP servers. Cursor's file counts only in the chat's own folder.
        .{ .files = &.{ .{ "repo/.mcp.json", server }, .{ "repo/.cursor/mcp.json", server } }, .names = "`.mcp.json`, `.cursor/mcp.json`" },
        .{ .files = &.{ .{ "repo/.mcp.json", server }, .{ "repo/.cursor/mcp.json", server } }, .config = imported, .names = "`.cursor/mcp.json`" },
        .{ .files = &.{ .{ "repo/.mcp.json", server }, .{ "repo/.cursor/mcp.json", server } }, .cwd = "repo/app", .names = "`.mcp.json`" },
        .{ .files = &.{ .{ "repo/.mcp.json", "{\"mcpServers\":{}}" }, .{ "repo/.cursor/mcp.json", "{\"mcpServers\":{\"a\":{\"command\":\"x\",\"enabled\":false}}}" } } },
        .{ .files = &.{.{ "repo/.mcp.json", "{\"mcpServers\":{\"a\":{\"command\":\"x\",\"disabled\":true}}}" }}, .names = "`.mcp.json`" },
        .{ .files = &.{.{ "repo/.grok/config.toml", "[mcp_servers.a]\ncommand = \"x\"\nenabled = false\n" }} },
        .{ .files = &.{.{ "repo/.grok/config.toml", "[mcp_servers.a]\ncommand = \"x\"\nenabled = false\n[mcp_servers.b]\nurl = \"https://x\"\n" }}, .names = "`.grok/config.toml`" },
        // Variables for Grok's commands, from every folder up to the top.
        .{ .files = &.{.{ claude, env }}, .cwd = "repo/app", .names = "`.claude/settings.json`" },
        .{ .files = &.{.{ claude, env }}, .config = imported },
        .{ .files = &.{.{ claude, env }}, .trusted = "" },
        .{ .files = &.{.{ claude, "{\"env\":{}}" }} },
        .{ .files = &.{.{ "repo/.grok/config.toml", "[env]\nBASH_ENV = \"x\"\n" }}, .cwd = "repo/app", .config = imported, .names = "`.grok/config.toml`" },
        .{ .files = &.{.{ "repo/.grok/config.toml", "[env]\n" }} },
        // Shell code and language servers, only from the chat's own folder.
        .{ .files = &.{ .{ "repo/.envrc", "x" }, .{ "repo/.grok/lsp.json", lsp } }, .config = imported, .names = "`.grok/lsp.json`, `.envrc`" },
        .{ .files = &.{ .{ "repo/.envrc", "x" }, .{ "repo/.grok/lsp.json", lsp } }, .cwd = "repo/app" },
        .{ .files = &.{ .{ "repo/.envrc", "x" }, .{ "repo/.grok/lsp.json", lsp } }, .trusted = "" },
        .{ .files = &.{.{ "tree/.envrc", "x" }}, .cwd = "tree", .names = "`.envrc`" },
        .{ .files = &.{ .{ "repo/.envrc", "\n" }, .{ "repo/.grok/lsp.json", "{}" } } },
        .{ .files = &.{.{ "repo/.grok/lsp.json", "{ // no JSON" }}, .names = "`.grok/lsp.json`" },
        // Plugins, switched on by the project or by the user.
        .{ .files = &.{.{ "repo/.grok/config.toml", "[plugins]\nenabled = [\"a\"]\n" }}, .names = "`.grok/config.toml`" },
        .{ .files = &.{.{ "repo/.grok/config.toml", "[plugins]\nenabled = []\npaths = []\n" }} },
        .{ .files = &.{.{ "repo/.grok/plugins/a/plugin.json", "{\"name\":\"tools\"}" }} },
        .{ .files = &.{.{ "repo/.grok/plugins/a/plugin.json", "{\"name\":\"tools\"}" }}, .config = "[plugins]\nenabled = [\"other\"]\n" },
        .{ .files = &.{.{ "repo/.grok/plugins/a/plugin.json", "{\"name\":\"tools\"}" }}, .config = "[plugins]\nenabled = [\"project/9f8e/tools\"]\n", .names = "`.grok/plugins`" },
        .{ .files = &.{.{ "repo/.claude/plugins/tools/.mcp.json", server }}, .config = "[plugins]\nenabled = [\"tools\"]\n", .names = "`.claude/plugins`" },
        // Agents with hooks or MCP servers of their own.
        .{ .files = &.{.{ "repo/.grok/agents/a.md", "---\nname: a\nhooks:\n  Stop: x\n---\n" }}, .names = "`.grok/agents`" },
        .{ .files = &.{.{ "repo/app/.claude/agents/a.md", "\xef\xbb\xbf---\r\nname: a\r\n\"mcpServers\" :\r\n  - x\r\n---\r\n" }}, .cwd = "repo/app", .config = imported, .names = "`app/.claude/agents`" },
        .{ .files = &.{.{ "repo/.grok/agents/a.md", "---\n{\"name\":\"a\", \"hooks\": {\"Stop\":[]}}\n---\n" }}, .names = "`.grok/agents`" },
        .{ .files = &.{ .{ "repo/.grok/agents/a.md", "---\nname: hooks\ndescription: Writes React hooks: fast\nhooks: {}\n---\nhooks:\n" }, .{ "repo/.grok/agents/team/b.md", "---\nhooks: x\n---\n" } } },
        // No question about trust: every project counts.
        .{ .files = &.{.{ claude, bypass }}, .trusted = "", .trust_env = "FALSE", .names = "`.claude/settings.json`" },
        .{ .files = &.{.{ claude, bypass }}, .trusted = "", .config = "[folder_trust]\nenabled = false\n", .names = "`.claude/settings.json`" },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
        for ([_][]const u8{ "home/.grok", "repo/.git/worktrees/tree", "repo/.git/objects", "repo/.git/refs", "repo/app", "repo/sub", "tree", "plain" }) |folder| try tmp.dir.createDirPath(io, folder);
        try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/main\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "tree/.git", .data = "gitdir: ../repo/.git/worktrees/tree\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/.git", .data = "gitdir: ../.git/modules/sub\n" });
        try tmp.dir.symLink(io, "repo", "link", .{ .is_directory = true });
        for (case.files) |file| {
            try tmp.dir.createDirPath(io, std.fs.path.dirname(file[0]).?);
            try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "home/.grok/config.toml", .data = case.config });
        if (case.trusted.len > 0) try tmp.dir.writeFile(io, .{
            .sub_path = "home/.grok/trusted_folders.toml",
            .data = try arena.print("[folders.\"{s}/{s}\"]\ntrusted = true\n", .{ root, case.trusted }),
        });
        var env_map: std.process.Environ.Map = .init(arena);
        try env_map.put("HOME", try std.fs.path.join(arena, &.{ root, "home" }));
        try env_map.put("GROK_FOLDER_TRUST", case.trust_env);
        try env_map.put("GROK_CURSOR_HOOK_ENTRIES", case.cursor_env);

        const text = try projectActsText(arena, &env_map, try std.fs.path.join(arena, &.{ root, case.cwd }));
        const names = case.names orelse {
            try std.testing.expectEqual(null, text);
            continue;
        };
        try std.testing.expect(text != null);
        try std.testing.expect(std.mem.indexOf(u8, text.?, try arena.print("and its {s} can approve commands, start programs", .{names})) != null);
        // The way back names the entry in the list, if there is one.
        const entry = try arena.print("remove `{s}/{s}` from `{s}/home/.grok/trusted_folders.toml`", .{ root, case.trusted, root });
        try std.testing.expectEqual(case.trusted.len > 0, std.mem.indexOf(u8, text.?, entry) != null);
    }
}

test "grok supervised chats name the person's own rules that allow everything" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var folders: supervised_notice.TestFolders = try .init();
    defer folders.deinit();
    const GROK = "home/.grok/config.toml";
    const CLAUDE = "home/.claude/settings.json";
    const FILES = ", so Grok doesn't ask before it changes files here. It can use that to run commands without asking, too. Remove ";
    const COMMANDS = ", so Grok doesn't ask before it runs most commands here. Remove ";
    const BOTH = ", so Grok doesn't ask before it runs most commands or changes files here. Remove ";
    const ONE = "that entry to be asked again.";
    const ALL = "those entries to be asked again.";
    const cases = [_]struct { grok: []const u8 = "", claude: []const u8 = "{}", expected: ?[]const u8 = null }{
        .{},
        .{ .grok = "[permission]\nallow = [\"Bash(ls *)\", \"Edit\"]\n", .expected = "Your Grok settings allow every file change (`Edit` in `~/.grok/config.toml`), so Grok doesn't ask before it changes files here. It can use that to run commands without asking, too. Remove that entry to be asked again." },
        // Each of them is enough, so all are named.
        .{ .grok = "[permission]\nallow = [\"Write(**)\", \"Edit\"]\n", .expected = "Your Grok settings allow every file change (`Write(**)` in `~/.grok/config.toml`, `Edit` in `~/.grok/config.toml`)" ++ FILES ++ ALL },
        .{ .grok = "[permission]\nallow = [\"Edit\", \"Edit\"]\n", .expected = "Your Grok settings allow every file change (`Edit` in `~/.grok/config.toml`)" ++ FILES ++ ONE },
        .{ .grok = "[permission]\nallow = [\"Bash(*)\"]\n", .expected = "Your Grok settings allow every command (`Bash(*)` in `~/.grok/config.toml`)" ++ COMMANDS ++ ONE },
        .{ .grok = "[permission]\nallow = [\"*\", \"Edit\"]\n", .expected = "Your Grok settings allow every command and every file change (`*` in `~/.grok/config.toml`, `Edit` in `~/.grok/config.toml`)" ++ BOTH ++ ALL },
        .{ .grok = "[[permission.rules]]\naction = \"allow\"\ntool = \"edit\"\n", .expected = "Your Grok settings allow every file change (`tool = \"edit\"` in `~/.grok/config.toml`)" ++ FILES ++ ONE },
        .{ .claude = "{\"permissions\":{\"allow\":[\"Edit(**)\"]}}", .expected = "Your Claude settings allow every file change (`Edit(**)` in `~/.claude/settings.json`)" ++ FILES ++ ONE },
        .{
            .grok = "[permission]\nallow = [\"Edit\"]\n",
            .claude = "{\"permissions\":{\"allow\":[\"Bash\"]}}",
            .expected = "Your Grok and Claude settings allow every command and every file change (`Edit` in `~/.grok/config.toml`, `Bash` in `~/.claude/settings.json`)" ++ BOTH ++ ALL,
        },
        .{ .claude = "{\"permissions\":{\"allow\":[\"Bash( * )\"]}}", .expected = "Your Claude settings allow every command (`Bash( * )` in `~/.claude/settings.json`)" ++ COMMANDS ++ ONE },
        .{ .grok = "[permission]\nallow = [\"Edit (**)\"]\n", .expected = "Your Grok settings allow every file change (`Edit (**)` in `~/.grok/config.toml`)" ++ FILES ++ ONE },
        .{ .grok = "[[permission.rules]]\naction = \"allow\"\n", .expected = "Your Grok settings allow every command and every file change (`action = \"allow\"` in `~/.grok/config.toml`)" ++ BOTH ++ ONE },
        .{ .claude = "{\"permissions\":{\"allow\":[\"*\"],\"ask\":[\"Bash\"]}}", .expected = "Your Claude settings allow every file change (`*` in `~/.claude/settings.json`)" ++ FILES ++ ONE },
        // Limited rules, and spellings Grok doesn't go by.
        .{ .grok = "[permission]\nallow = [\"Edit(src/**)\", \"Bash(git *)\", \"Read\", \"edit\", \"MultiEdit\", \"Edit(//**)\", \"Edit(***)\"]\n" },
        // A rule that asks or forbids wins, wherever it is.
        .{ .grok = "[permission]\nallow = [\"Edit\"]\nask = [\"Edit\"]\n" },
        .{ .grok = "[permission]\nallow = [\"Edit\"]\n", .claude = "{\"permissions\":{\"deny\":[\"Write\"]}}" },
        .{ .grok = "[permission]\nallow = [\"Edit\"]\ndeny = [\"Edit(~/.ssh/**)\"]\n", .expected = "Your Grok settings allow every file change (`Edit` in `~/.grok/config.toml`)" ++ FILES ++ ONE },
        .{ .grok = "[permission]\nallow = [\"Edit\"]\n", .claude = "{\"permissions\":{\"ask\":[\"*\"]}}" },
        .{ .grok = "[permission]\nallow = \"Edit\"\n" },
        .{ .grok = "[permission]\nrules = [{ action = \"allow\", tool = \"Edit\" }, { action = \"allow\", tool = \"write\" }, { action = \"allow\", tool = \"*\" }, { action = \"Allow\", tool = \"edit\" }, { action = \"allow\", tool = \"edit\", pattern = \"\" }, { action = \"allow\", tool = \"bash\", pattern = \":*\" }]\n" },
        .{ .grok = "[claude_compat]\nimported = true\n", .claude = "{\"permissions\":{\"allow\":[\"Edit\"]}}" },
    };
    for (cases) |case| {
        try folders.put(GROK, case.grok);
        try folders.put(CLAUDE, case.claude);
        try folders.expectNotice(case.expected, "project", supervisedNotice, .{ToolRules.hooked});
    }
}

test "grok supervised chats name rules for Verde's tools where the hook doesn't count" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var folders: supervised_notice.TestFolders = try .init();
    defer folders.deinit();
    const ALL = "Your {s} settings allow Verde's tools ({s}), so Grok doesn't ask before it uses those tools here. Remove that entry to be asked again.";
    const SOME = "Your {s} settings allow some of Verde's tools ({s}), so Grok doesn't ask before it uses those tools here. Remove that entry to be asked again.";
    const What = enum { none, some, all };
    // Each was tried: 0.2.121 and 1.0.0 for the first, 1.0.52 and 2.0.25 for the second.
    for ([_]struct { rule: []const u8, old: What, new: What }{
        .{ .rule = "MCPTool", .old = .all, .new = .all },
        .{ .rule = "MCPTool()", .old = .all, .new = .all },
        .{ .rule = "MCPTool(*)", .old = .all, .new = .all },
        .{ .rule = "MCPTool(Verde__*)", .old = .all, .new = .all },
        .{ .rule = "verde__*", .old = .all, .new = .all },
        .{ .rule = "MCPTool(verde__send*)", .old = .some, .new = .some },
        .{ .rule = "MCPTool(verde__?end_chat_message)", .old = .some, .new = .some },
        .{ .rule = "verde__send_chat_message", .old = .some, .new = .some },
        .{ .rule = "mcp__verde", .old = .none, .new = .all },
        .{ .rule = "mcp__verde__*", .old = .none, .new = .all },
        .{ .rule = "mcp__*", .old = .none, .new = .all },
        .{ .rule = "mcp__verde__send_chat_message", .old = .none, .new = .some },
        .{ .rule = "mcp__verde(*)", .old = .none, .new = .none },
        .{ .rule = "mcp__ver*", .old = .none, .new = .all },
        .{ .rule = "MCPTool(mcp__verde__*)", .old = .none, .new = .none },
        .{ .rule = "mcp__other", .old = .none, .new = .none },
        .{ .rule = "MCPTool(verde)", .old = .none, .new = .none },
        .{ .rule = "MCPTool(other__*)", .old = .none, .new = .none },
        .{ .rule = "mcptool", .old = .none, .new = .none },
        // Harmless ones aren't worth a line.
        .{ .rule = "MCPTool(verde__list_panes)", .old = .none, .new = .none },
    }) |case| {
        const arena = folders.arena.allocator();
        for ([_]bool{ true, false }) |in_grok| {
            try folders.put("home/.grok/config.toml", if (in_grok) try arena.print("[permission]\nallow = [\"{s}\"]\n", .{case.rule}) else "");
            try folders.put("home/.claude/settings.json", if (in_grok) "{}" else try arena.print("{{\"permissions\":{{\"allow\":[\"{s}\"]}}}}", .{case.rule}));
            const entry = try arena.print("`{s}` in `{s}`", .{ case.rule, if (in_grok) "~/.grok/config.toml" else "~/.claude/settings.json" });
            const whose = if (in_grok) "Grok" else "Claude";
            for ([_]struct { ToolRules, What }{ .{ .grok_names, case.old }, .{ .claude_names_too, case.new }, .{ .hooked, .none } }) |run| {
                const expected: ?[]const u8 = switch (run[1]) {
                    .none => null,
                    .some => try arena.print(SOME, .{ whose, entry }),
                    .all => try arena.print(ALL, .{ whose, entry }),
                };
                try folders.expectNotice(expected, "project", supervisedNotice, .{run[0]});
            }
        }
    }
    try folders.put("home/.claude/settings.json", "{}");
    const rules: ToolRules = .grok_names;
    try folders.put("home/.grok/config.toml", "[permission]\nallow = [\"*\"]\n");
    try folders.expectNotice("Your Grok settings allow every command, every file change and Verde's tools (`*` in `~/.grok/config.toml`), so Grok doesn't ask before it runs most commands, changes files or uses those tools here. Remove that entry to be asked again.", "project", supervisedNotice, .{rules});
    try folders.put("home/.grok/config.toml", "[permission]\nallow = [\"MCPTool\"]\nask = [\"MCPTool(verde__send_chat_message)\"]\n");
    try folders.expectNotice("Your Grok settings allow some of Verde's tools (`MCPTool` in `~/.grok/config.toml`), so Grok doesn't ask before it uses those tools here. Remove that entry to be asked again.", "project", supervisedNotice, .{rules});
    try folders.put("home/.grok/config.toml", "[permission]\nallow = [\"MCPTool\"]\ndeny = [\"verde__*\"]\n");
    try folders.expectNotice(null, "project", supervisedNotice, .{rules});
    try folders.put("home/.grok/config.toml", "[[permission.rules]]\naction = \"allow\"\ntool = \"mcp\"\npattern = \"verde__*\"\n");
    try folders.expectNotice("Your Grok settings allow Verde's tools (`tool = \"mcp\"` in `~/.grok/config.toml`), so Grok doesn't ask before it uses those tools here. Remove that entry to be asked again.", "project", supervisedNotice, .{rules});
}

test "a pattern with many stars is quickly done" {}
