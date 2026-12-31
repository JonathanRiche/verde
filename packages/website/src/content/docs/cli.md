---
title: CLI reference
description: The verde CLI surface — updates, offline state, live browser and chat control, persistent terminal sessions, integrations, completion, and exit codes.
section: Reference
order: 7
slug: cli
---

## Overview

`verde` is both the desktop launcher and a CLI for reading persisted state and
controlling a running app. CLI-only commands run before any window opens, so you can
use them from scripts without opening a window.

```bash
verde                         # Launch the desktop app
verde app                     # Launch the desktop app explicitly
verde --help                  # Show CLI help
verde version [--json]        # Print version metadata
verde update [--json]         # Install the latest Verde release
verde capabilities [--json]   # Print supported CLI/live features
verde open <url> [--json]     # Open a URL in this Verde workspace's browser pane
verde completion <shell>      # Print shell completion script
verde state <command>         # Read persisted state while the app is closed
verde notify [options]        # Update the current terminal surface
verde integrations <command>  # Inspect and install optional provider hooks
verde theme <command>         # Import, validate, export, or reset themes
verde session <command>       # Manage persistent terminal sessions
verde daemon <command>        # Show or restart the background session daemon
verde bug-report [command]    # Draft, review, and submit a bug report for Verde
verde mcp                     # Run Verde's stdio MCP bridge
verde herdr <command>         # Open or inspect local Herdr-backed workspaces
verde runtime <command>       # Manage non-secret runtime connection profiles
verde machines [command]      # Show local and paired machine health, resources, and active agents
verde usage [view]            # Show provider plan limits, resets, measured tokens, and costs
verde live <command>          # Control or inspect the running app
```

Use `--json` when scripting. Live IPC responses use a stable envelope:

```json
{ "id": 1, "ok": true, "result": {} }
```

Errors return `ok: false` with an `error.code` and `error.message`.

## Updates

```bash
verde update
verde update --json
```

On Linux and macOS, `verde update` runs the official installer in the
foreground, shows progress and errors, and exits only when installation
finishes. A failed download or install returns a nonzero exit code. With
`--json`, installer output goes to stderr and stdout contains the final
result: `installed`, `package_manager_required`, or an error with `ok: false`.
Restart Verde after a successful install. Windows starts its installer after
the app exits.

**Settings → App → Updates → Install update** runs this same `verde update`
command in a terminal pane. Keep Verde open until it finishes, then restart it.
Both entry points target the running installation's directory.

For Arch package-managed installs, the card shows a package-manager command
and **Copy update command**. Run the copied `yay -Syu`, `paru -Syu`, or
`sudo pacman -Syu` command in your terminal. AUR packages need an AUR helper;
if neither helper is installed, install one before running the suggested
`yay` command. Curl installs on Arch still use the public installer.

The card also shows the installed version, release notes, **Check now**, and
the **Check automatically** preference.

## Machines and usage

Read-only fleet commands query the local session daemon for machine health and
provider usage without launching a window or running a model turn.

```bash
verde machines [list]       [--host <name|id>]... [--refresh] [--json]
verde machines show <host>  [--refresh] [--json]
verde usage [limits]        [--host <name|id>]... [--provider <name>] [--refresh] [--json]
verde usage tokens          [--host <name|id>]... [--provider <name>] [--model <id>] [--range 24h|7d|30d|all] [--refresh] [--json]
verde usage cost            [--host <name|id>]... [--provider <name>] [--model <id>] [--range 24h|7d|30d|all] [--refresh] [--json]
```

- `machines` reports CPU, memory, disk free/total, and active agent counts for
  this machine and authorized paired hosts. Offline, stale, and older hosts are
  shown explicitly without failing healthy rows.
- `usage limits` shows turn-free provider plan limits, remaining percentages,
  reset times, and pace indicators where supported.
- `usage tokens` and `usage cost` summarize measured Verde chat turns since
  tracking began (terminal sessions are not included). Reported and estimated
  costs stay separate and are never presented as a billing statement.
- `--host` matches a machine label, `runtime_id`, `profile_id`, or `local`
  (ambiguous labels exit `2` with candidates).

## Runtime connection profiles

Runtime commands manage the desktop's non-secret profile document without
opening the app. They are currently offline administration commands. Mutations
serialize across processes and replace the owner-only document atomically:

```bash
verde runtime path [--json]
verde runtime list [--json]
verde runtime add-ssh --label "Build VM" --host devbox \
  [--user verde] [--ssh-port 22] [--gateway-port 7420] \
  [--expected-runtime-id <32-lowercase-hex-id>] [--json]
verde runtime remove --id <profile-id> [--json]
```

Local is built in and is not stored as a user profile. SSH host aliases,
keys, agents, jump hosts, and host-key policy remain owned by normal SSH
configuration. These commands deliberately have no token option: gateway
bearers and provider credentials must never enter shell history, process
arguments, or `runtime-profiles.json`.

The profile CLI is available before the native Remote selector is enabled.
The secure tunnel, handshake, targeted heartbeat/general-RPC manager, durable
identity pinning, and immutable per-thread route foundations are implemented,
but credential-store hydration and selector/chat-execution wiring are not yet
end to end. Adding a profile therefore does not move or remotely run an
existing thread.

## Theme packages

Theme commands run without launching the desktop UI. Imports accept local JSON,
ordinary HTTP(S) URLs, and GitHub `blob` links. A successful import installs and
activates the theme; it then appears alongside the built-in themes in the
Settings theme dropdown. `verde theme reset` returns to the platform default
(Omarchy when installed, otherwise Auto).

```bash
verde theme import <file-or-url> [--dry-run] [--json]
verde theme validate <file-or-url> [--json]
verde theme export [file] [--name <name>] [--json]
verde theme reset [--json]

# Hosted example from the Verde theme gallery
verde theme validate https://verdeai.dev/themes/kanagawa.json
verde theme import https://verdeai.dev/themes/kanagawa.json
```

`validate` and `import --dry-run` do not change `verde.json`. `export` resolves
Omarchy-derived colors into a portable package, so the result can be used on
Linux, macOS, or Windows. Theme packages only apply allowlisted visual colors
and optional UI/terminal font sizes; font-family and command settings are never
imported.

## Offline state commands

State commands read Verde's persisted SQLite state and do not require the app
to be running.

```bash
verde state path [--json]
verde state workspaces [--json]
verde state panes --project <id|index|path|current> [--json]
verde state threads --project <id|index|path|current> [--json]
verde state transcript --project <id|index|path|current> --thread <index|provider-id> [--json]
```

- `path` prints the per-user data directory and `state.sqlite` location.
- `workspaces` lists imported projects and the selected workspace. `projects`
  remains an alias for compatibility.
- `panes` prints the saved workspace layout and terminal dock state for a project.
- `threads` lists saved chat threads for a project.
- `transcript` prints one saved chat transcript by thread index or provider thread id.

## Live discovery commands

Live commands talk to the running desktop app over current-user local IPC: a
Unix socket on Linux/macOS or a named pipe on Windows. Start the app first.

```bash
verde live capabilities [--json]
verde live status [--json]
verde live projects [--json]
verde live active [--json]
verde live panes [--project <id|index|path|current>] [--json]
verde live threads [--project <id|index|path|current>] [--json]
verde live terminals [--project <id|index|path|current>] [--json]
verde live surfaces [--json]
verde live processes [--json]
verde live inspect --pane <pane-id> [--project <id|index|path|current>] [--json]
verde live inspect --focused [--json]
verde live browser status [--json]
verde live workspace select --project <id|index|path|current> [--json]
verde live workspace create --path /path/to/project [--json]
verde live workspace rename --project <id|index|path|current> --label "New name" [--json]
verde live workspace close --project <id|index|path|current> [--json]
verde live workspace reopen [--project <id|index|path>] [--json]
```

- `capabilities` prints the live method list without requiring the app to be running.
- `status` returns protocol version, app pid, selected project, focused pane, current pane graph, terminal/process summary, and browser runtime state.
- `active` returns the current project and focused pane.
- `surfaces` lists terminal surface status and attention metadata. Unacknowledged
  completions persist across app and terminal-daemon restarts until the pane is
  focused or the completion is cleared through the surface controls.
- `panes` and `threads` expose native-chat `completion_pending` and
  `completed_at_ms` fields. Focusing that chat pane through `pane focus`
  acknowledges and clears the durable completion.
- `workspace close` removes a workspace from the active sidebar without
  deleting its saved threads or layout. `archive` is an alias for `close`.
- `workspace reopen` restores the specified closed workspace, or the most
  recently closed one when `--project` is omitted.

## Browser control

```bash
verde live browser status [--json]
verde live browser open --url https://example.com [--project <id|index|path|current|self>] [--json]
verde live browser navigate --url https://example.com [--json]
verde live browser close [--json]
verde live browser toggle [--json]
verde live browser back [--json]
verde live browser forward [--json]
verde live browser reload [--json]
verde live browser focus [--json]
verde live browser blur [--json]
verde live browser select-all [--json]
verde live browser copy [--json]
verde live browser cut [--json]
verde live browser paste-text --text "hello" [--json]
verde live browser eval --script "document.title" [--json]
verde live browser screenshot [--json]
verde live browser post-json --json-payload '{"type":"ping"}' [--json]
verde live browser inspector-enable [--json]
verde live browser inspector-disable [--json]
verde live browser inspector-toggle [--json]
verde live browser inspector-mode --mode point|draw-box|draw-freeform [--json]
```

The browser pane uses the host platform's native webview (WPE WebKit, WKWebView,
or WebView2). `browser open` opens a URL in the workspace's browser pane,
creating one if needed. `browser eval` runs JavaScript in the loaded page and
returns the result as JSON. The inspector commands control
[Design Mode](/docs/design-mode) for browser-to-agent visual feedback.
`browser screenshot` stores and returns the visible viewport as PNG data when
the active presentation exposes a CPU-side frame. Native child-view backends
return `unsupported` until their platform snapshot path is available.
`select-all` and `copy` operate on the focused page element or selection;
`cut` and `paste-text` target the focused editable element.

## Chat control

Chat commands resolve the target workspace pane to a chat thread and drive it
through the same composer / send path as the UI.

```bash
verde live chat open --workspace <id> --provider codex [--model <id>] [--reasoning low|medium|high|xhigh] [--fast|--no-fast] [--access supervised|full_access] [--parent-thread-id <id>] [--json]
verde live chat present --workspace <id> --thread <thread-id> [--pane <pane-id>] [--axis horizontal|vertical] [--json]
verde live chat status --pane <pane-id> [--json]
verde live chat transcript --pane <pane-id> [--json]
verde live chat draft set --pane <pane-id> --text "Reply with exactly: ok" [--json]
verde live chat draft append --pane <pane-id> --text " and more" [--json]
verde live chat send --pane <pane-id> [--prompt "fix the tests"] [--json]
verde live chat followup --pane <pane-id> --prompt "now run the linter" [--json]
verde live chat stop --pane <pane-id> [--json]
verde live chat approve --pane <pane-id> [--json]
verde live chat approve --pane <pane-id> --turn <turn-id> --call <call-id> --decision approve|deny [--json]
```

- `open` validates provider/model reasoning and Fast settings before creating
  the pane. Its response and subsequent `status` responses report the effective
  reasoning effort, reasoning variant, Fast mode, and service tier.
- `open --parent-thread-id <id>` links the new chat to an existing chat (for
  example a Companion delegating work), so it shows in that chat's crew and
  reports back to it, the same as MCP `open_chat` with `parent_thread_id`.
- `open --access supervised` opens the new chat as
  [**Supervised**](/docs/chat#configure-a-run); chats you open have full access
  otherwise. When an agent runs the command, the chat is supervised while any
  supervised chat is running, and `--access full_access` is then refused.
- An agent can change the effort of a chat it started or orchestrates:
  `verde live chat send --thread <id> --reasoning <effort> --parent-thread-id <own-thread-id>`.
  It applies from that turn on. An effort the model does not support is refused
  with the list of valid ones.
- `approve`, and `stop` for a chat that waits for a tool approval, are yours to
  run. Run by an agent they are usually refused and the request keeps waiting;
  agents use the MCP tools for the chats they started.
- `present` shows an existing saved chat by its thread id, the same as MCP
  `present_chat`. A chat that was closed or archived is reopened first with
  its id, transcript, and settings intact. The result then has
  `reopened: true`. It never changes desktop focus.
- `status` returns the current draft, send state, and pending approval status.
- `transcript` returns persisted messages for the pane's thread.
- `draft set` replaces the current draft; `draft append` appends to it.
- `send` sends `--prompt`, `--text`, or a trailing prompt argument. If no prompt is supplied, it sends the current draft.
- `followup` steers a prompt into the pane's **running** turn. It is
  daemon-led: it resolves the pane's thread through the session daemon, never
  changes focus, presentation, or the composer draft, and returns structured
  results — `disposition: "steered"` on success, `invalid_state` when the pane
  has no running turn (nothing is staged as a draft), and `not_found` for a
  missing pane or thread. Steering currently supports Claude local-CLI turns;
  other provider harnesses return a structured unsupported error.
- `stop` aborts the current send for that chat thread.
- `approve` answers one request, named by `--turn` and `--call`. Without them it
  shows the request that waits in the pane, with the commands to answer it, then
  answers nothing and exits with status 2. In a script, read both ids from
  `pending_approval` in `status --json`. `--decision` accepts `approve`
  or `deny`. If that request is no longer waiting, nothing is answered and the
  command says so.
  When an agent runs it, it usually returns `access_denied` and the request
  waits for you: a shell can't prove which chat it belongs to. Agents use the
  `approve_chat_turn` tool instead.

Chat turns run in the session daemon, so an accepted turn keeps running and
lands durably even if the desktop window is closed or restarted mid-turn.
Drafts and staged image attachments persist with their thread across pane
switches and app restarts.

## Terminal and process control

Terminal commands resolve the target workspace pane to its terminal dock and
write through the same active PTY input path as the UI.

```bash
verde live terminal write --pane <pane-id> --text $'cargo test\r' [--json]
verde live terminal write --focused --text $'printf "ok\\n"\r' [--json]
verde live terminal key --pane <pane-id> --key enter [--json]
verde live terminal key --pane <pane-id> --chord ctrl+c [--json]
verde live terminal submit --pane <pane-id> [--json]
verde live terminal tail --pane <pane-id> [--lines <count>] [--json]
verde live terminal screen --pane <pane-id> [--lines <count>] [--json]
verde live process list [--project <id|index|path|current>] [--json]
verde live process start --name <name> [--project <id|index|path|current>] [--json]
verde live process stop --name <name> [--project <id|index|path|current>] [--json]
verde live process restart --name <name> [--project <id|index|path|current>] [--json]
verde live process inspect --name <name> [--project <id|index|path|current>] [--json]
verde live process logs --name <name> [--project <id|index|path|current>] [--json]
verde live agent open --provider codex|claude|opencode|cursor|grok|antigravity [--project <id|index|path|current>] [--json]
verde live stack start [--project <id|index|path|current>] [--json]
verde live stack stop [--project <id|index|path|current>] [--json]
verde live stack restart [--project <id|index|path|current>] [--json]
verde live stack status [--project <id|index|path|current>] [--json]
```

- `terminal write` sends raw text to the active terminal tab/pane. Include `\r`
  when you want to submit a shell command. A stopped session is restarted
  before the write.
- `terminal key` sends one validated atomic key chord without changing desktop
  focus. Use `--key` with `--ctrl`, `--alt`, `--shift`, or `--super`, or pass a
  chord such as `ctrl+c`. `terminal submit` is an atomic Enter alias.
- Supported keys are Enter, Escape, Tab, arrows, Home/End, PageUp/PageDown,
  Backspace/Delete, Space, F1-F12, letters, and digits. Arbitrary escape
  sequences are rejected.
- Key actions do not restart stopped or missing sessions. They can still submit
  or interrupt work, so automation should resolve an explicit pane id and
  inspect the target before sending Enter or another consequential key.
- `terminal tail` returns recent terminal output; `screen` returns the current
  visible terminal screen.
- `process start`, `stop`, and `restart` control entries loaded from `verde.toml`.
- `agent open --provider <name>` opens that provider's first-class TUI in the
  selected workspace without requiring a `verde.toml` entry. Grok is detected
  from `PATH` and launched with `--no-auto-update`.
- `stack start`, `stop`, and `restart` apply the same action to every configured process and agent in the selected workspace.

## Pane management

```bash
verde live pane split --pane <pane-id> --kind chat|terminal --axis horizontal|vertical [--json]
verde live pane focus --pane <pane-id> [--json]
verde live pane resize --first <pane-id> --second <pane-id> --axis horizontal|vertical --ratio <0..1> [--json]
verde live pane move --pane <pane-id> --direction left|right|up|down [--json]
verde live pane maximize --pane <pane-id> [--json]
verde live pane close --pane <pane-id> [--json]
verde live palette list [--json]
verde live palette run --command pane.split_terminal_down [--json]
```

## Persistent terminal sessions

The session daemon keeps terminal processes addressable independently of a
particular visible pane. List and inspect sessions even when the desktop app is
not running; persisted metadata remains available if the daemon is offline.

```bash
verde session list [--json]
verde session inspect --id <session-id> [--json]
verde session new [--workspace <id>] [--cwd <path>] [--name <name>] -- <command...>
verde session attach --id <session-id>
verde session write --id <session-id> --text $'cargo test\r' [--json]
verde session tail --id <session-id> [--lines <count>] [--json]
verde session screen --id <session-id> [--lines <count>] [--json]
verde session kill --id <session-id> [--json]
verde session cleanup [--json]
```

`attach` is interactive. For automation, prefer `write`, `tail`, and `screen`
with an explicit session id.

## Background service (session daemon)

After an update, Verde replaces an older session daemon once it has no running
terminal sessions, chat turns or managed processes. Until then the old daemon
keeps serving and newer features stay off.

```bash
verde daemon status [--json]            # Version, protocol, and whether an upgrade is waiting
verde daemon restart [--json]           # Restart now if nothing is running; otherwise list what is
verde daemon restart --force [--json]   # End running terminal sessions, turns and managed processes, then restart
```

`restart` exits `1` when the daemon was not restarted (busy without `--force`,
or still busy when the 30-second budget ran out).

## Leased commands

```bash
verde lease run -- <command> [args...]
```

Runs a build, test, or install under a workspace lease, so agents do not step on
each other. Shared resources such as installs wait in line; different build and
test commands run in parallel. An identical command that is already running, or
just succeeded on unchanged files, shows that run's output instead of running
again. The command's exit code is passed through, and the lease is released when
it ends. `verde lease run --help` lists the options.

On Linux with systemd, each command runs in its own scope, so a build that runs
out of memory does not take Verde or the agent that started it down with it. If
the program is not found, the exit code is `127` and the message is part of the
command's output.

## Bug reports

`verde bug-report` drafts a bug report for Verde from the app's own recent
logs. It works with the app closed, so it is also the way to report an app
that will not start. The **Report a bug…** command in the desktop command
palette runs this same command and shows the draft for review.

```bash
verde bug-report --describe "Chat pane froze after pasting"   # Draft and print it
verde bug-report --since 2h --json                            # Wider window, JSON
verde bug-report --no-triage                                  # Logs only, no model
verde bug-report list                                         # Saved drafts
verde bug-report show latest                                  # Print a draft again
verde bug-report submit latest                                # Review, confirm, file
verde bug-report submit <id> --yes --json                     # File without a prompt
```

Drafting does three things and sends nothing to GitHub:

1. Reads the end of `logs/verde.stderr.log` and `logs/last-crash.log` in the
   [state folder](/docs/config) for the chosen window (`--since`, default
   `30m`, at most `24h`), keeps the lines that look like errors, warnings or
   restarts (40 at most), and adds the Verde version, OS, session type and
   background service status.
2. Redacts that text on your machine: tokens, keys, passwords, cookies,
   emails, IP addresses, the host and user names, and home-directory paths.
   Only the redacted text is ever sent anywhere.
3. Asks your default new-chat provider and model for a triage. The provider
   gets a fixed, versioned brief (shown in the draft as `verde-triage-brief/1`)
   telling it to treat the log text as data, change nothing, keep
   observations apart from hypotheses, and list what evidence is missing. Its
   tool requests are denied.

The draft is saved under `bug-reports/` in the state folder and uses one
template: summary, expected and actual behavior, steps to reproduce (only
when known), evidence, and build information. If no provider is installed or
signed in, or the app's background service is older than this feature, you
still get a draft from the logs; it says why there is no triage.

`submit` files the draft as a public issue in
[JonathanRiche/verde](https://github.com/JonathanRiche/verde/issues) with the
GitHub CLI (`gh`) and prints the issue URL. It asks for confirmation on a
terminal and needs `--yes` anywhere else; `verde bug-report --submit --yes`
drafts and files in one step. `--title` and `--body-file` replace the draft's
text with your reviewed version (redacted again before sending).

If `gh` is missing or signed out, or GitHub cannot be reached, the command
exits `1` with the reason (`gh_missing`, `gh_unauthenticated`, `offline`) and
keeps the draft; run `submit` again later. Submitting twice never files two
issues: a filed draft returns its URL, and after an attempt that may have
reached GitHub the next one looks for the issue before creating it.

## Scheduled tasks

A scheduled task sends a prompt into a chat later or on a repeat. The session
daemon owns them, so they fire with the desktop app closed, and the CLI, MCP
tools, the Companion, and the mobile apps all manage the same list.

```bash
verde schedule list [--workspace <id>] [--json]
verde schedule show <schedule-id> [--json]
verde schedule add --prompt <text> [--name <name>] --workspace <id> \
  (--thread <thread-id> | --provider <provider> [--model <model>]) \
  (--at "YYYY-MM-DD HH:MM" | --in 30m | --every 2h | --daily HH:MM [--weekdays mon-fri]) \
  [--parent-thread-id <thread-id> [--parent-workspace <id>]] \
  [--access supervised|full_access] [--disabled] [--json]
verde schedule enable|disable|remove|run <schedule-id> [--json]
verde schedule access <schedule-id> supervised|full_access [--json]
```

- **Target.** `--thread` sends each run into an existing chat. `--provider`
  (with an optional `--model`) opens a new chat in the workspace on every run,
  titled with the task's name. `--workspace` defaults to `VERDE_WORKSPACE_ID`.
- **Repeat.** `--at` runs once at a local date and time, `--in` runs once after
  a delay, `--every` repeats on an interval (5 minutes to 7 days), and `--daily`
  runs at a local time, optionally only on `--weekdays` such as `mon-fri`,
  `sat,sun`, `weekdays`, or `weekends`. Durations take `m`, `h`, or `d`.
- **Reporting back.** With `--parent-thread-id`, new chats a run opens are linked
  to that chat and report their results to it, the same way `open_chat` links a
  child.
- **Access.** New chats a run opens have full access unless `--access supervised`
  is given. For a task an agent creates, they get at most the access that agent
  has, with [one exception](/docs/chat#configure-a-run). A task also becomes
  supervised when a supervised agent changes its prompt, workspace, provider or
  model. `list` and `show` say when a task is supervised, and `access` sets it to
  what you want. Only you can use `access`, not an agent. A Verde from before this
  ignores the setting and runs the task with full access.
- `run` fires a task now without moving its next run; a one-time task is used
  up. `--disabled` creates a task paused; `enable` and `disable` toggle it.
- `--name` defaults to the first line of the prompt.

Times are the desktop machine's local time and follow daylight saving changes.
After each run the next run is counted from that moment, so runs missed while
the daemon was stopped never stack up: a missed task fires once when the daemon
starts again and reports `late`. If the target chat is busy, the prompt is
queued as a follow-up and the task reports `queued`. Each task's last status is
`ok`, `queued`, `late`, or `failed` (with an error message).

## MCP bridge

`verde mcp` starts a JSONL stdio MCP server that exposes Verde's local live
controls to compatible agents. It is primarily used by agent integrations;
most users do not invoke it directly. The bridge handles MCP initialization,
tool discovery, and tool calls, and requires the relevant live Verde target for
operations that control the app.

The bridge includes embedded-browser tools for status, open/navigation, DOM
inspection, selector-based click and typing, and viewport screenshots. Browser
actions correlate asynchronous webview evaluation results before returning to
the agent. Potentially sensitive clicks, password entry, and form submission
require an explicit confirmed retry so the agent client can ask the user first.

`send_terminal_key` exposes the same atomic terminal-key path to MCP clients. It
requires `pane_id`, accepts an optional workspace selector, and takes either a
named key plus modifier booleans or a chord. It preserves desktop focus and
does not restart a stopped session.

### Chat control over MCP

The bridge exposes the full GUI-chat surface to agents: `open_chat`,
`present_chat`, `send_chat_message`, `get_chat_draft` / `set_chat_draft`,
`read_chat_thread`, `tail_chat_turn`, `stop_chat_turn`, `approve_chat_turn`,
and `queue_chat_followup`, plus `list_workspaces` / `list_panes` for
discovery.

- `present_chat` shows a saved chat in the desktop by its thread id. A chat
  absent from the desktop because it was closed or archived is reopened
  durably first (`reopened: true`). Reopening keeps its id, transcript, and
  settings.
- `read_chat_thread` and `queue_chat_followup` are **daemon-direct**: they
  read persisted thread state through the session daemon, so they work even
  when the GUI has paged the thread out of memory.
- `queue_chat_followup` steers a prompt into a running turn with the same
  semantics as `verde live chat followup` — structured
  `steered` / `invalid_state` / `not_found` results, no focus or composer
  changes, and no silent draft staging when the turn is idle.
- `approve_chat_turn` answers only for chats the calling agent is proven to
  have started, itself or through a schedule it made. For any other chat, and
  always for the agent's own, it returns `access_denied` and the request waits
  for you. Chats running on Claude (2.1.326 or newer), Codex (0.146.0 or newer,
  on Windows 0.149.0), Grok, Cursor, Antigravity, fx or Muse can prove that with
  Verde's MCP integration on, and so can companions on OpenCode, Pi and an older
  Codex.
- Capabilities are granular: a tool that cannot run in the current
  configuration returns `capability_unavailable` instead of failing
  ambiguously. Discover the active surface with `verde capabilities --json`.

`list_schedules`, `create_schedule`, `update_schedule`, `delete_schedule`, and
`run_schedule` manage [scheduled tasks](#scheduled-tasks) with the same fields
as the daemon's `schedule.*` methods. An agent should pass its own thread id as
`parent_thread_id` so new chats a run opens report back to it.

### Process coordination and retained outcomes

The MCP bridge exposes `list_processes`, `check_command`, `acquire_lease`,
`release_lease`, and `wait_for_process` for shared workspace coordination.
`list_processes` combines configured processes, active terminal commands, GUI
agent turns, background tasks, and active leases.

Terminal commands keep the same stable process id as they move from active to
final. Final records are retained in memory for 15 minutes, up to 32 per
workspace, and report status `completed`, `failed`, `cancelled`, `crashed`, or
`unknown`. When available they also include `finished_at_ms`, `exit_code`,
`signal`, `cancellation_reason`, and ownership details. Retained records do not
survive an app restart.

`wait_for_process` waits up to 300 seconds by default, with a 900-second cap.
Its tracking outcome is `completed`, `replaced`, `gone`, or `timed_out`.
`completed` means a final record for that id was found; it does not mean the
command exited successfully. Inspect the returned `process.status` and exit
fields. A disappearing terminal command remains observable as `stopping`
during a short finalization grace period so waiters do not receive a premature
`gone`.

## Agent skill

Verde publishes an agent skill that teaches coding agents (Claude Code, Codex,
Cursor, OpenCode, and others) to use the MCP tools and `verde` CLI above:
delegating to other chats, leased builds, tracked processes, terminals, the
built-in browser, and schedules, along with Verde's focus and shared-resource
rules. Install it with the [`skills` CLI](https://github.com/vercel-labs/skills):

```bash
npx skills add JonathanRiche/verde --skill verde        # current project
npx skills add JonathanRiche/verde --skill verde -g     # all projects
```

The source is
[`skills/verde/SKILL.md`](https://github.com/JonathanRiche/verde/blob/master/skills/verde/SKILL.md).
Agents without a skill system can read that file as plain instructions. The
MCP tools need **Settings → Agents → Enable Verde MCP**.

## Provider integrations

Provider hooks are optional add-ons that let agent CLIs drive Verde's sidebar
status pips. They never overwrite provider config or change provider
login/auth behavior.

```bash
verde integrations list [--json]
verde integrations doctor [--json]
verde integrations install <claude|codex|amp|opencode|cursor|grok|antigravity|pi|fx> [--global]
verde integrations remove <claude|codex|amp|opencode|cursor|grok|antigravity|pi|fx> [--global]
verde integrations disable <claude|codex|amp|opencode|cursor|grok|antigravity|pi|fx>
```

- **Claude / Codex** hooks are project-local (`.claude/settings.local.json` / `.codex/hooks.json`); `--global` installs them in `~/.claude/settings.json` / `~/.codex/hooks.json` instead.
- **Cursor** supports project-local `.cursor/hooks.json` and a `--global`
  installer at `~/.cursor/hooks.json`. Verde merges its entries without
  replacing unrelated hooks.
- **Grok** uses an isolated personal hook at
  `$GROK_HOME/hooks/verde-notify.json`, defaulting to
  `~/.grok/hooks/verde-notify.json`; install or remove it with `--global`.
- **Antigravity** merges one `verde-notify` entry into
  `~/.gemini/config/hooks.json` next to your own named hooks; install or
  remove it with `--global`.
- **Amp** uses a global lifecycle plugin at `~/.config/amp/plugins/verde-notify.ts` (install with `--global`). The plugin is a no-op outside Verde panes.
- **OpenCode** uses a global lifecycle plugin at
  `~/.config/opencode/plugin/verde-notify.ts`.
- **Pi** uses a global extension at
  `~/.pi/agent/extensions/verde-notify.ts`. It reports settled lifecycle state
  and follows `/name` session-title changes, falling back to the submitted
  prompt before a session is named.
- **FX** reports lifecycle directly through Verde's built-in compatibility
  endpoint. Its native session/workspace terminal title remains authoritative,
  so no hook file is required.

## Local Herdr handoff

Herdr opens or attaches local Verde workspaces and syncs pane state for
terminal/TUI handoff. `handoff` and `unlink` require the app to be running.

```bash
verde herdr status [--json]
verde herdr open --herdr-workspace <id> [--session <name>] [--cwd <path>] [--local-dir <path>] [--json]
verde herdr handoff [--workspace <id|index|path|current>] [--all] [--session <name>] [--dry-run] [--json]
verde herdr unlink [--workspace <id|index|path|current>] [--all] [--json]
```

## Terminal surface notifications

Verde terminal children receive identity variables such as `VERDE=1`,
`VERDE_SESSION_ID`, `VERDE_WORKSPACE_ID`, `VERDE_WORKSPACE_PATH`, `VERDE_DOCK_ID`,
`VERDE_PANE_ID`, `VERDE_SOCKET`, `VERDE_LIVE_SOCKET`,
`VERDE_SESSIONIZER_SOCKET`, and `VERDE_CLI`. Terminal tools can use those
variables to update their pane surface:

```bash
verde notify --title "Codex needs input" --body "Approve command?" --status waiting
verde notify --status working --progress 0.4 --label "Running tests"
verde notify --status done --title "Agent finished"
verde notify --clear
```

`--status` accepts `idle`, `working`, `waiting`, `done`, or `error`. Combined
with `--progress` (0..1), it drives the surface's progress bar.

## Selectors and exit codes

- Use `--pane <id>` for deterministic automation.
- Use `--focused` for interactive smoke tests.
- Use `--project current` for the selected project, or pass a project index, id, or path.
- Chat commands require a chat pane. Terminal commands require a terminal pane.

| Exit | Meaning                                                                            |
| ---- | --------------------------------------------------------------------------------- |
| `0`  | CLI command parsed and, for live commands, received an `ok: true` response.       |
| `1`  | Command failure, including a live or daemon response with `ok: false`.            |
| `2`  | Invalid CLI arguments.                                                              |
| `3`  | Live server is not running or not ready.                                            |
| `4`  | Offline state target not found.                                                    |

Live IPC request failures print the JSON envelope with error codes such as
`not_found`, `invalid_request`, `invalid_target`, `rejected`, `unsupported`, or
`method_not_found`, then exit `1`. Read the envelope's `error.code` to tell
failures apart. `verde notify` is the exception: agent hooks call it, so a live `ok: false`
reply does not change its exit status.

## Shell completion

`verde completion` prints static completion scripts for bash, zsh, fish, and
PowerShell.
The generated completions cover command names, nested live-control commands,
flags, and fixed flag values such as `--kind chat|terminal`,
`--axis horizontal|vertical`, and `--decision approve|deny`.

```bash
verde completion bash
verde completion zsh
verde completion fish
verde completion powershell
```

Common install patterns:

```bash
# bash
verde completion bash > ~/.local/share/bash-completion/completions/verde

# zsh
mkdir -p ~/.zfunc
verde completion zsh > ~/.zfunc/_verde
# Ensure ~/.zfunc is in fpath before compinit, for example:
# fpath=(~/.zfunc $fpath)

# fish
verde completion fish > ~/.config/fish/completions/verde.fish
```

The first completion slice is intentionally static so tab completion stays fast
and never depends on the desktop app being open. Dynamic project, pane,
process, and thread completions can be layered on top of this later.
