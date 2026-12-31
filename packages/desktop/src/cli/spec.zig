const std = @import("std");

pub const shells = [_][]const u8{ "bash", "zsh", "fish", "powershell" };
pub const encodings = [_][]const u8{ "json", "jsonl" };

pub const top_level_commands = [_][]const u8{
    "app",
    "help",
    "version",
    "update",
    "capabilities",
    "share",
    "links",
    "open",
    "herdr",
    "runtime",
    "theme",
    "state",
    "notify",
    "integrations",
    "session",
    "schedule",
    "machines",
    "usage",
    "core",
    "daemon",
    "bug-report",
    "live",
    "mcp",
    "lease",
    "completion",
};

pub const links_commands = [_][]const u8{"open"};
pub const share_commands = [_][]const u8{ "list", "delete" };

pub const theme_commands = [_][]const u8{
    "import",
    "validate",
    "export",
    "reset",
};

pub const state_commands = [_][]const u8{
    "path",
    "workspaces",
    "panes",
    "threads",
    "transcript",
};

pub const herdr_commands = [_][]const u8{
    "open",
    "handoff",
    "unlink",
    "status",
};

pub const runtime_commands = [_][]const u8{
    "path",
    "list",
    "add-ssh",
    "remove",
    "default",
    "pair",
    "pair-status",
};

pub const integration_commands = [_][]const u8{
    "list",
    "doctor",
    "install",
    "remove",
    "disable",
};

pub const integration_providers = [_][]const u8{
    "claude",
    "codex",
    "amp",
    "opencode",
    "cursor",
    "grok",
    "antigravity",
    "pi",
    "fx",
};

pub const session_commands = [_][]const u8{
    "list",
    "inspect",
    "new",
    "attach",
    "write",
    "tail",
    "screen",
    "kill",
    "cleanup",
};

pub const schedule_commands = [_][]const u8{
    "list",
    "show",
    "add",
    "enable",
    "disable",
    "remove",
    "run",
    "access",
};

pub const machines_commands = [_][]const u8{
    "list",
    "show",
};

pub const usage_commands = [_][]const u8{
    "limits",
    "tokens",
    "cost",
};

pub const usage_range_values = [_][]const u8{
    "24h",
    "7d",
    "30d",
    "all",
};

pub const core_commands = [_][]const u8{
    "status",
    "capabilities",
};

pub const daemon_commands = [_][]const u8{
    "status",
    "restart",
};

pub const bug_report_commands = [_][]const u8{ "draft", "show", "list", "submit" };
pub const bug_report_flags = [_][]const u8{ "--describe", "--since", "--no-triage", "--submit", "--yes", "--title", "--body-file", "--json" };

pub const mcp_commands = [_][]const u8{
    "serve",
    "stats",
    "errors",
};

pub const live_commands = [_][]const u8{
    "status",
    "capabilities",
    "workspaces",
    "panes",
    "active",
    "threads",
    "terminals",
    "surfaces",
    "processes",
    "inspect",
    "workspace",
    "pane",
    "tab",
    "chat",
    "browser",
    "palette",
    "terminal",
    "process",
    "agent",
    "stack",
    "issue",
};

pub const live_capabilities = [_][]const u8{
    "status",
    "capabilities",
    "workspaces",
    "panes",
    "active",
    "inspect",
    "threads",
    "terminals",
    "herdr.open",
    "herdr.handoff",
    "herdr.unlink",
    "herdr.status",
    "runtime.pair",
    "runtime.pair.status",
    "surfaces",
    "surface.list",
    "surface.inspect",
    "surface.focus",
    "surface.clearAttention",
    "notification.create",
    "notification.update",
    "notification.clear",
    "processes",
    "workspace.select",
    "workspace.create",
    "workspace.rename",
    "workspace.identity",
    "workspace.close",
    "workspace.reopen",
    "workspace.archive",
    "workspace.processes",
    "workspace.checkCommand",
    "workspace.acquireLease",
    "workspace.releaseLease",
    "pane.focus",
    "pane.split",
    "pane.resize",
    "pane.move",
    "pane.maximize",
    "pane.close",
    "tab.select",
    "tab.add",
    "chat.open",
    "chat.open_subagent",
    "chat.status",
    "chat.transcript",
    "chat.draft.get",
    "chat.draft.set",
    "chat.draft.append",
    "chat.send",
    "chat.followup",
    "chat.stop",
    "chat.approve",
    "chat.review",
    "browser.open",
    "browser.navigate",
    "browser.tabOpen",
    "browser.status",
    "browser.close",
    "browser.toggle",
    "browser.back",
    "browser.forward",
    "browser.reload",
    "browser.focus",
    "browser.blur",
    "browser.toolbarHit",
    "browser.selectAllFocused",
    "browser.copyFocused",
    "browser.cutFocused",
    "browser.pasteTextFocused",
    "browser.eval",
    "browser.screenshot",
    "browser.postJson",
    "browser.inspector.enable",
    "browser.inspector.disable",
    "browser.inspector.toggle",
    "browser.inspector.mode",
    "browser.inspector.menuOpen",
    "browser.inspector.menuClose",
    "browser.overlay.workspaceMenuOpen",
    "browser.overlay.workspaceMenuClose",
    "browser.overlay.sidebarMenuOpen",
    "browser.overlay.sidebarMenuClose",
    "browser.overlay.composerMenuOpen",
    "browser.overlay.composerMenuClose",
    "browser.overlay.workspaceModalOpen",
    "browser.overlay.workspaceModalClose",
    "browser.overlay.threadModalOpen",
    "browser.overlay.threadModalClose",
    "browser.overlay.imageModalOpen",
    "browser.overlay.imageModalClose",
    "browser.overlay.transcriptModalOpen",
    "browser.overlay.transcriptModalClose",
    "palette.list",
    "palette.run",
    "terminal.write",
    "terminal.key",
    "terminal.tail",
    "terminal.screen",
    "process.list",
    "process.inspect",
    "process.start",
    "process.stop",
    "process.restart",
    "process.logs",
    "agent.open",
    "stack.status",
    "stack.start",
    "stack.stop",
    "stack.restart",
    "issue.list",
    "issue.view",
    "chat.send.issue",
};

/// Stable chat-tool names exposed by the stdio MCP bridge.
pub const mcp_chat_tools = [_][]const u8{
    "publish_link",
    "update_link",
    "unpublish_link",
    "list_links",
    "list_hosts",
    "list_machines",
    "get_usage",
    "list_models",
    "get_client_info",
    "open_chat",
    "present_chat",
    "set_chat_draft",
    "get_chat_draft",
    "send_chat_message",
    "list_linked_chats",
    "ask_user",
    "answer_question",
    "report_chat_blocked",
    "report_chat_milestone",
    "clear_linked_chats",
    "mark_reviewed",
    "queue_chat_followup",
    "tail_chat_turn",
    "approve_chat_turn",
    "stop_chat_turn",
    "read_chat_thread",
    "list_issues",
    "read_issue",
    "list_schedules",
    "create_schedule",
    "update_schedule",
    "delete_schedule",
    "run_schedule",
    "remember",
    "forget",
    "journal",
    "propose_routine",
    "request_workspace",
    "update_soul",
    "update_user",
    "update_profile",
    "set_autonomy",
    "set_scope",
    "finish_setup",
    "react",
    "add_rule",
    "update_rule",
    "remove_rule",
    "commit",
    "resolve_commitment",
    "checkpoint",
    "record_decision",
    "list_decisions",
    "update_decision",
    "resolve_decision",
    "create_skill",
    "update_skill",
    "remove_skill",
};

pub const pane_commands = [_][]const u8{
    "focus",
    "split",
    "resize",
    "move",
    "maximize",
    "close",
};

pub const tab_commands = [_][]const u8{
    "select",
    "add",
};

pub const workspace_commands = [_][]const u8{
    "select",
    "create",
    "rename",
    "identity",
    "close",
    "reopen",
    "archive",
};

pub const chat_commands = [_][]const u8{
    "open",
    "present",
    "status",
    "transcript",
    "draft",
    "send",
    "followup",
    "stop",
    "approve",
    "review",
};

pub const chat_draft_commands = [_][]const u8{ "get", "set", "append" };

pub const browser_commands = [_][]const u8{
    "open",
    "navigate",
    "status",
    "close",
    "toggle",
    "back",
    "forward",
    "reload",
    "restart",
    "reset",
    "pointer-down",
    "pointer-move",
    "pointer-up",
    "focus",
    "blur",
    "toolbar-hit",
    "select-all",
    "copy",
    "cut",
    "paste-text",
    "eval",
    "screenshot",
    "post-json",
    "inspector-enable",
    "inspector-disable",
    "inspector-toggle",
    "inspector-mode",
    "inspector-menu-open",
    "inspector-menu-close",
    "workspace-menu-open",
    "workspace-menu-close",
    "sidebar-menu-open",
    "sidebar-menu-close",
    "composer-menu-open",
    "composer-menu-close",
    "workspace-modal-open",
    "workspace-modal-close",
    "thread-modal-open",
    "thread-modal-close",
    "image-modal-open",
    "image-modal-close",
    "transcript-modal-open",
    "transcript-modal-close",
};

pub const terminal_commands = [_][]const u8{ "write", "key", "submit", "tail", "screen" };
pub const palette_commands = [_][]const u8{ "list", "run" };
pub const process_commands = [_][]const u8{ "list", "inspect", "start", "stop", "restart", "logs" };
pub const agent_commands = [_][]const u8{"open"};
pub const stack_commands = [_][]const u8{ "status", "start", "stop", "restart" };

pub const issue_commands = [_][]const u8{ "list", "view" };

pub const all_flags = [_][]const u8{
    "--help",
    "-h",
    "--json",
    "--id",
    "--workspace",
    "--herdr-workspace",
    "--project",
    "--thread",
    "--parent-thread-id",
    "--pane",
    "--focused",
    "--no-focus",
    "--present",
    "--kind",
    "--axis",
    "--first",
    "--second",
    "--ratio",
    "--direction",
    "--path",
    "--url",
    "--text",
    "--key",
    "--chord",
    "--target",
    "--title",
    "--include-hidden",
    "--body",
    "--status",
    "--progress",
    "--label",
    "--profile",
    "--session",
    "--cwd",
    "--local-dir",
    "--host",
    "--user",
    "--ssh-port",
    "--gateway-port",
    "--expected-runtime-id",
    "--all",
    "--dry-run",
    "--dock",
    "--clear",
    "--quiet",
    "--prompt",
    "--call",
    "--decision",
    "--name",
    "--provider",
    "--model",
    "--reasoning",
    "--reasoning-variant",
    "--fast",
    "--no-fast",
    "--access",
    "--on",
    "--off",
    "--toggle",
    "--lines",
    "--script",
    "--json-payload",
    "--mode",
    "--command",
    "--x",
    "--y",
    "--button",
    "--ctrl",
    "--shift",
    "--alt",
    "--super",
    "--at",
    "--in",
    "--every",
    "--daily",
    "--weekdays",
    "--parent-workspace",
    "--disabled",
    "--issue",
    "--filter",
    "--search",
    "--state",
    "--limit",
    "--refresh",
    "--range",
    "--describe",
    "--since",
    "--no-triage",
    "--submit",
    "--yes",
    "--body-file",
};

pub const json_flags = [_][]const u8{"--json"};
pub const workspace_json_flags = [_][]const u8{ "--workspace", "--json" };
pub const project_json_flags = workspace_json_flags;
pub const herdr_open_flags = [_][]const u8{ "--session", "--herdr-workspace", "--cwd", "--local-dir", "--pane", "--json" };
pub const herdr_handoff_flags = [_][]const u8{ "--workspace", "--project", "--all", "--session", "--dry-run", "--json" };
pub const herdr_unlink_flags = [_][]const u8{ "--workspace", "--project", "--all", "--json" };
pub const runtime_add_ssh_flags = [_][]const u8{
    "--label",
    "--host",
    "--user",
    "--ssh-port",
    "--gateway-port",
    "--expected-runtime-id",
    "--json",
};
pub const runtime_remove_flags = [_][]const u8{ "--id", "--json" };
pub const runtime_default_flags = [_][]const u8{ "--workspace", "--profile", "--clear", "--json" };
pub const session_id_json_flags = [_][]const u8{ "--id", "--json" };
pub const session_new_flags = [_][]const u8{ "--workspace", "--name", "--json" };
pub const session_attach_flags = [_][]const u8{ "--id", "--workspace", "--pane" };
pub const session_write_flags = [_][]const u8{ "--id", "--text", "--json" };
pub const session_tail_flags = [_][]const u8{ "--id", "--lines", "--json" };
pub const pane_flags = [_][]const u8{ "--workspace", "--pane", "--focused", "--json" };
pub const pane_split_flags = [_][]const u8{ "--workspace", "--pane", "--focused", "--kind", "--axis", "--json" };
pub const pane_resize_flags = [_][]const u8{ "--workspace", "--pane", "--focused", "--first", "--second", "--axis", "--ratio", "--json" };
pub const pane_move_flags = [_][]const u8{ "--workspace", "--pane", "--focused", "--direction", "--json" };
pub const pane_maximize_flags = [_][]const u8{ "--workspace", "--pane", "--focused", "--on", "--off", "--toggle", "--json" };
pub const workspace_select_flags = [_][]const u8{ "--workspace", "--project", "--json" };
pub const workspace_create_flags = [_][]const u8{ "--path", "--json" };
pub const workspace_rename_flags = [_][]const u8{ "--workspace", "--project", "--label", "--json" };
pub const workspace_identity_flags = [_][]const u8{ "--workspace", "--project", "--icon", "--color", "--json" };
pub const workspace_close_flags = [_][]const u8{ "--workspace", "--project", "--json" };
pub const workspace_reopen_flags = [_][]const u8{ "--workspace", "--project", "--json" };
pub const workspace_archive_flags = workspace_close_flags;
pub const chat_open_flags = [_][]const u8{
    "--workspace",
    "--project",
    "--provider",
    "--model",
    "--reasoning",
    "--reasoning-variant",
    "--fast",
    "--no-fast",
    "--access",
    "--pane",
    "--axis",
    "--no-focus",
    "--present",
    "--parent-thread-id",
    "--json",
};
pub const chat_draft_flags = [_][]const u8{ "--workspace", "--pane", "--focused", "--thread", "--text", "--json" };
pub const chat_send_flags = [_][]const u8{ "--workspace", "--pane", "--focused", "--prompt", "--text", "--reasoning", "--reasoning-variant", "--parent-thread-id", "--json" };
pub const chat_approve_flags = [_][]const u8{ "--workspace", "--pane", "--focused", "--turn", "--call", "--decision", "--json" };
pub const terminal_write_flags = [_][]const u8{ "--workspace", "--pane", "--focused", "--text", "--json" };
pub const terminal_key_flags = [_][]const u8{ "--workspace", "--pane", "--focused", "--key", "--chord", "--ctrl", "--alt", "--shift", "--super", "--json" };
pub const browser_eval_flags = [_][]const u8{ "--script", "--json" };
pub const browser_pointer_flags = [_][]const u8{ "--x", "--y", "--button", "--ctrl", "--shift", "--alt", "--super", "--json" };
pub const browser_open_flags = [_][]const u8{ "--url", "--workspace", "--project", "--json" };
pub const browser_navigate_flags = [_][]const u8{ "--url", "--json" };
pub const browser_post_json_flags = [_][]const u8{ "--json-payload", "--json" };
pub const browser_toolbar_hit_flags = [_][]const u8{ "--target", "--json" };
pub const browser_paste_text_flags = [_][]const u8{ "--text", "--json" };
pub const browser_inspector_mode_flags = [_][]const u8{ "--mode", "--json" };
pub const palette_run_flags = [_][]const u8{ "--command", "--json" };
pub const terminal_tail_flags = [_][]const u8{ "--workspace", "--pane", "--focused", "--lines", "--json" };
pub const process_flags = [_][]const u8{ "--workspace", "--pane", "--focused", "--name", "--lines", "--json" };
pub const agent_flags = [_][]const u8{ "--workspace", "--provider", "--json" };
pub const schedule_list_flags = [_][]const u8{ "--workspace", "--json" };
pub const schedule_add_flags = [_][]const u8{
    "--prompt",
    "--name",
    "--workspace",
    "--thread",
    "--provider",
    "--model",
    "--at",
    "--in",
    "--every",
    "--daily",
    "--weekdays",
    "--parent-thread-id",
    "--parent-workspace",
    "--access",
    "--disabled",
    "--json",
};

pub const kind_values = [_][]const u8{ "chat", "terminal" };
pub const axis_values = [_][]const u8{ "horizontal", "vertical" };
pub const direction_values = [_][]const u8{ "left", "right", "up", "down" };
pub const decision_values = [_][]const u8{ "approve", "deny" };
pub const provider_values = [_][]const u8{ "opencode", "codex", "claude", "cursor", "pi", "grok", "antigravity" };
pub const reasoning_values = [_][]const u8{ "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "persistent" };
pub const inspector_mode_values = [_][]const u8{ "point", "draw-box", "draw-freeform" };
pub const terminal_key_values = [_][]const u8{
    "enter",
    "escape",
    "tab",
    "up",
    "down",
    "left",
    "right",
    "home",
    "end",
    "pageup",
    "pagedown",
    "backspace",
    "delete",
    "space",
    "f1",
    "f2",
    "f3",
    "f4",
    "f5",
    "f6",
    "f7",
    "f8",
    "f9",
    "f10",
    "f11",
    "f12",
    "a",
    "b",
    "c",
    "d",
    "e",
    "f",
    "g",
    "h",
    "i",
    "j",
    "k",
    "l",
    "m",
    "n",
    "o",
    "p",
    "q",
    "r",
    "s",
    "t",
    "u",
    "v",
    "w",
    "x",
    "y",
    "z",
    "0",
    "1",
    "2",
    "3",
    "4",
    "5",
    "6",
    "7",
    "8",
    "9",
};
pub const runtime_profile_values = [_][]const u8{"local"};

pub fn shellSupported(name: []const u8) bool {
    for (shells) |shell| {
        if (std.mem.eql(u8, name, shell)) return true;
    }
    return false;
}
