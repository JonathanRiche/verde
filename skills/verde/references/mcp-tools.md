# Verde MCP tools

Every tool exposed by the `verde` MCP server (`verde mcp`, or the HTTP server
registered by **Settings → Agents → Enable Verde MCP**). **Bold** parameters are
required. **RO** marks tools annotated read-only (safe to call without asking).

Workspace selectors: `workspace_id` wants a stable id; `workspace` accepts an id,
index, path, or `current`. Prefer stable ids.

## Discovery and chats

| Tool | Parameters | Notes |
| --- | --- | --- |
| `list_hosts` (RO) | `caller_token` | Lists this machine (`local: true`) and, for verified companions, paired remote hosts with readiness, scopes, and `usable_tools`. |
| `list_workspaces` (RO) | `host`, `caller_token` | Durable workspaces from the session daemon (or paired `host` for companions). |
| `list_panes` (RO) | `workspace` | Chat and terminal panes grouped into tabs (local only). |
| `list_chat_threads` (RO) | `host`, `caller_token`, `workspace_id`, `query`, `open`, `limit`, `cursor` | Search chat history, including closed chats. |
| `read_chat_thread` (RO) | **`workspace_id`**, **`local_thread_id`**, `host`, `caller_token` | Durable transcript, works without the GUI. |
| `open_chat` | **`workspace_id`**, **`provider`**, `host`, `caller_token`, `parent_thread_id`, `model`, `reasoning_effort` or `reasoning_variant`, `fast_mode`, `access_mode`, `target_pane_id`, `axis`, `present` | Creates a durable thread; never creates workspaces or takes focus. The chat gets at most your running turn's access: if that is supervised, so is the chat, and `opencode`, `pi` and custom agents are then refused. `access_mode: supervised` asks for less; the result's `access_mode` and `access_note` say what it got and why. The chat runs in the background, listed in the desktop sidebar while it works, with no pane or tabspace; pass `present: true` (or a `target_pane_id`) only when the user asks to see it, which opens it in a tabspace. `present_chat` or dragging the sidebar row shows it later. |
| `present_chat` | **`workspace_id`**, **`local_thread_id`**, `target_pane_id`, `axis` | Shows (and reopens if closed) a saved chat without focus (local only). |
| `send_chat_message` | **`workspace_id`**, **`local_thread_id`**, **`prompt`**, `host`, `caller_token`, `parent_thread_id`, `title`, `project_path`, `turn_id` | Returns `turn_id`; queued if the thread is busy. `turn_id` makes retries idempotent; with `host`, use the `turn_id` in the reply afterwards. `project_path` is local-only (rejected on remote `host`). |
| `queue_chat_followup` | **`workspace_id`**, **`pane_id`**, **`prompt`**, `image_paths`, `steer_id`, `parent_thread_id` | Steers a running turn (local only); `invalid_state` when idle or unsupported. Reuse `steer_id` on retry. |
| `tail_chat_turn` (RO) | **`turn_id`**, `after_seq`, `host`, `caller_token` | Streamed events and status; resolves remote turns by `turn_id` for the owning companion. |
| `approve_chat_turn` | **`turn_id`**, **`call_id`**, `decision` (`approve`/`deny`), `host`, `caller_token` | Answers a pending tool approval (local or remote delegated turn) of a chat you opened with `open_chat`, or that a schedule you made opened; companions also pass `caller_token`. Any other returns `access_denied` and waits for the user. |
| `stop_chat_turn` (destructive) | **`turn_id`**, `followup_pending`, `host`, `caller_token` | Stopping a finished turn is a no-op. While the chat waits for a tool approval, only for one you opened with `open_chat`, like `approve_chat_turn`; any other returns `access_denied` and keeps waiting. |
| `get_chat_draft` (RO) / `set_chat_draft` | `pane_id` or `local_thread_id` (+ `workspace_id`), `text`, `append` | Reads or stages composer text without sending (local only). |
| `list_linked_chats` (RO) | **`workspace_id`**, **`parent_thread_id`**, `host`, `caller_token` | Your delegated children (including remote children) and their status. |
| `clear_linked_chats` | **`workspace_id`**, **`parent_thread_id`**, `link_id`, `host`, `caller_token` | Unlinks one child, or all finished ones. Does not cancel. |
| `report_chat_milestone` | **`turn_id`** (of your own chat), **`summary`** | Posts an explicit milestone to the delegating parent without ending your turn or task. Not for routine progress. |
| `report_chat_blocked` | **`turn_id`** (of your own chat), **`reason`**, `waiting_for_resources` | Notifies the parent (or user), then yield. Resources such as `build` or `port:3000` resume you automatically when free. |
| `add_workspace_tab` | `kind` (`chat`/`terminal`), `workspace` | Opens a background tab without changing selection. |
| `close_pane` (destructive) | **`workspace`**, **`pane_id`** | Only when the user asked. |

## Schedules

| Tool | Parameters | Notes |
| --- | --- | --- |
| `list_schedules` (RO) | `workspace_id`, `host`, `caller_token` | Soonest first, with last-run status. |
| `create_schedule` | **`prompt`**, **`target`**, **`repeat`**, `name`, `parent_thread_id`, `parent_workspace_id`, `enabled`, `access_mode`, `created_by`, `caller_token` | New chats its runs open keep your running turn's access level; `access_note` says which and why. See target/repeat shapes in SKILL.md. Works without the GUI. |
| `update_schedule` | **`id`**, `name`, `prompt`, `target`, `repeat`, `enabled`, `caller_token` | Only passed fields change. If your running turn is supervised and you change `prompt` or `target`, the chats it opens become supervised too, and only the user can change that back. |
| `delete_schedule` (destructive) | **`id`** | Chats from earlier runs are kept. |
| `run_schedule` | **`id`**, `caller_token` | Runs now; a one-time task is used up. A refused run uses nothing up. |

`target.provider` for `new_chat` accepts `codex`, `claude`, `opencode`,
`cursor`, `pi`, or `grok`.

## Leases and processes

| Tool | Parameters | Notes |
| --- | --- | --- |
| `list_processes` (RO) | `workspace` | Configured processes, terminal commands, agent turns, background tasks (with `runtime_profile` / `remote`), active leases. |
| `check_command` (RO) | **`command`**, `cwd`, `resources`, `owner`, `workspace` | Classifies a command and reports local conflicts before you start it. `build` is scoped to the exact command and `cwd`; remote-host work never conflicts. |
| `acquire_lease` | **`command`**, `cwd`, `resources`, `owner`, `ttl_ms` (default 120000, max 1 h), `force`, `workspace` | Call again to renew. Bare `build` is scoped to the exact command and `cwd`. Never set `force` without the user's say-so. |
| `release_lease` | `lease_id`, `owner`, `workspace` | Omitting `lease_id` releases all of the owner's leases. |
| `wait_for_process` (RO) | **`process_id`**, `timeout_ms` (default 300000, max 900000), `workspace` | `completed` is not success; read status and exit fields. |
| `start_process` / `restart_process` / `stop_process` | **`name`**, `workspace` | `verde.toml` processes; start and restart keep focus. Stop and restart are destructive. |
| `inspect_process` (RO) | **`name`**, `workspace` | |
| `tail_process_logs` (RO) | **`name`**, `workspace`, `lines` | |

Pass your Verde thread id as `owner`; chats on the same provider otherwise
share one owner. It defaults to `VERDE_SESSION_ID`.

## Terminals

| Tool | Parameters | Notes |
| --- | --- | --- |
| `read_surface_screen` (RO) | `pane_id` + `workspace`, or `session_id` | Visible screen text. |
| `tail_surface_output` (RO) | `pane_id` + `workspace`, or `session_id`; `lines` | Recent output. |
| `send_terminal_key` | `pane_id` + `workspace`, or `session_id`; `key` + `ctrl`/`alt`/`shift`/`super`, or `chord` | Keys: `enter`, `escape`, `tab`, `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`, `backspace`, `delete`, `space`, `f1`-`f12`, `a`-`z`, `0`-`9`. |
| `write_surface_text` | `pane_id` + `workspace`, or `session_id`; **`text`** | Raw write; can restart a stopped session. |
| `list_surfaces` (RO) / `inspect_surface` (RO) | | Registered terminal control surfaces; use `list_panes` for ordinary panes. |
| `notify_surface` / `clear_surface_attention` | | Set or clear a terminal surface's status and attention. |

`session_id` addressing talks to the session daemon directly and needs no GUI.

## Browser

All browser tools accept `workspace` or `workspace_id` (default: the agent's
workspace) and `thread_id` (address the browser in that chat's tab). Unknown
arguments are rejected.

| Tool | Parameters | Notes |
| --- | --- | --- |
| `browser_status` (RO) | | URL, tabs, last action result. |
| `open_browser` | `url` | Opens in your tab's side panel without focus. |
| `open_browser_tab` | **`url`** | Background tab in the existing browser pane; returns `tab_index`. |
| `navigate_browser` | **`url`** | |
| `inspect_browser_page` (RO) | `max_elements` (100), `text_limit` (12000) | Visible text plus interactive elements with refs. |
| `click_browser_element` | one of `selector`, `ref`, `role` (+ `name`), `label`; `confirmed` | Sensitive actions need `confirmed: true` after user confirmation. |
| `type_browser_text` | one target as above; **`text`**, `submit`, `confirmed` | Passwords and submission need confirmation. |
| `evaluate_browser_js` | **`script`**, `timeout_ms` (default 30000, max 60000) | Function body; use `return`. |
| `browser_pointer_input` | **`action`** (`pointerDown`/`pointerMove`/`pointerUp`), **`x`**, **`y`**, `button`, modifiers | Pane-local coordinates. |
| `capture_browser_screenshot` (RO) | | PNG when the backend supports CPU-frame capture. |
| `reset_browser` (destructive) / `restart_browser` | | Blank document / recreate backend. Only on a browser you own. |

## Remote runtimes

| Tool | Parameters | Notes |
| --- | --- | --- |
| `pair_runtime` | **`link`**, `label`, `device_label`, `expect_runtime_id` | The `verde://pair` link is a one-time secret: never echo or log it (local only). |
| `runtime_pair_status` | **`profile_id`** | `exchanging`, `awaiting_confirmation`, `paired`, `failed`, `unknown_profile` (local only). |

**Paired host support (companions only):** Only verified companions (with a valid caller token) may pass a non-local `host` (`runtime_id`, `profile_id`, or unique label from `list_hosts`). Covered tools: `list_workspaces`, `list_chat_threads`, `read_chat_thread`, `open_chat`, `send_chat_message`, `tail_chat_turn`, `approve_chat_turn`, `stop_chat_turn`, `list_linked_chats`, `clear_linked_chats`, `list_issues`, `read_issue`, and `list_schedules`. Not host-qualified: panes, tabs, `present_chat`, `queue_chat_followup`, drafts, schedule mutations, terminals, browser, processes, leases, and `pair_runtime`. Remote calls never fall back to local.
