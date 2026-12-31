---
title: Provider setup
description: How Verde talks to local coding-agent CLIs, plus per-provider setup and troubleshooting notes for Codex, Claude Code, OpenCode, Cursor, Pi, FX, Grok, Antigravity, Muse Code, Amp, and custom ACP agents.
section: Get started
order: 2
slug: providers
---

## How providers work

Verde does not host a model and does not relay your prompts through a hosted
backend. It spawns and talks to the coding-agent CLIs you already have on your
machine, and supports each agent in one or both of two modes:

- **GUI chat** — the provider drives Verde's native chat panes over its own
  protocol: streaming transcript, composer, slash commands, approvals.
- **Terminal TUI** — Verde launches the agent's own TUI inside an embedded
  Ghostty terminal pane, wired into the sidebar's live status pips.

| Provider    | GUI chat | Terminal TUI | How the GUI integration talks                                  |
| ----------- | -------- | ------------ | -------------------------------------------------------------- |
| Codex       | ✓        | ✓            | Runs the local `codex` CLI; boots `codex app-server` per thread |
| Claude Code | ✓        | ✓            | Anthropic's Claude Agent SDK against the local runtime          |
| OpenCode    | ✓        | ✓            | Drives the `opencode` CLI; starts `opencode serve` on demand    |
| Cursor      | ✓        | ✓            | Speaks to the Cursor CLI ACP server (`agent acp`)               |
| Pi          | ✓        | ✓            | Drives `pi --mode rpc` (JSONL over stdio), one process per turn |
| FX          | ✓        | ✓            | Speaks ACP to the `fx` CLI (`fx acp`), one process per turn     |
| Grok Build  | ✓        | ✓            | Speaks ACP to the `grok` CLI (`grok agent stdio`), one process per turn |
| Antigravity | ✓        | ✓            | Speaks ACP to Google's Antigravity CLI (`agy acp`), one process per turn |
| Muse Code   | ✓        | ✓            | Speaks the Muse Session Protocol to `muse serve`, one process per turn |
| Amp         | –        | ✓            | TUI-only — launches the `amp` CLI in a terminal pane            |
| Custom ACP  | ✓        | –            | Runs any command you configure that speaks ACP over stdio, one process per turn |

All of them run against the project directory you imported into Verde. Tokens,
transcripts, and project files stay on your machine. Any other agent CLI can
still run as-is in a terminal pane; it just has no native chat integration.

## Readiness check

If none of the GUI providers is available at launch, Verde opens **Connect an
AI provider**. Each provider reports **Ready**, **CLI not found**, **Sign-in
needed**, or **Could not verify** while Verde checks its executable and local
authentication. Install or sign in using the instructions below, then choose
**Check again**. **Open setup guide** returns to this page and **Not now**
dismisses the screen.

Amp is excluded from this check because it is TUI-only, and custom ACP agents
are managed in Settings instead (see [Custom ACP agents](#custom-acp-agents)). A GUI
provider can also become unavailable later—for example, after credentials
expire—in which case sending shows an explicit error instead of dropping the
prompt.

## Codex

Install the [Codex CLI](https://github.com/openai/codex) and authenticate:

```bash
codex login
```

Verify `codex` is on `PATH` from a normal shell. Verde starts `codex app-server`
when a Codex thread begins; you do not need to start it yourself.

If Verde stops unexpectedly while Codex is working, that Codex finishes its turn
first. On Linux and macOS a supervised chat it may still be working for says
**Waiting for Codex** and goes on once it has finished. Verde waits up to 20
minutes; after that, send the message again. **Stop** ends the waiting, not the
old Codex. That one ends two hours after Verde did at the latest, not counting
the time the computer was asleep. One that Verde v0.1.139 or older started has
no such limit: end it yourself or restart the computer.

Codex threads expose **Default** and **Fast** under the composer's **Run** pill.
The setting maps to Codex's `service_tier` / `fast_mode`. The Run menu also
shows the reasoning levels supported by the selected model and the thread's
access setting.

**Goals and reviews.** Codex works towards a `/goal` by itself, also between your
messages, when it can't ask you anything. So a goal needs **Full access**. In a
supervised chat Verde doesn't set one, and when you switch a chat to
**Supervised**, it pauses the active goal and ends what Codex is doing for it. A
command that is already running may still finish. The goal stays paused, also when
the chat has full access again, until you send `/goal active`. A goal Codex sets
itself in a supervised chat is paused too. `/review` runs with the chat's access
and is refused whatever would need your approval. If you connect Verde to a Codex
before 0.179 that you started yourself, a supervised chat that had full access
before refuses `/review`.

**From full access to supervised.** What a chat started with **Full access** keeps
that access in Codex. So before the first supervised message or command goes out,
Verde ends what is left of it: the chat's sub-agents, background commands and
goal. For that it archives the chat in Codex for a moment and brings it back;
nothing of the conversation is lost. The chat then says what was ended. Work that
was already done stays, and a program that was started to run on its own may still
be running.

This includes what the chat started in Codex before you changed its folder or
moved it to another agent, also when that agent isn't Codex.

- If a message, `/review` or `/compact` with full access is still at work, your
  message waits for it and says so. **Stop** ends the review or compacting too. A
  command doesn't wait and tells you to send it again.
- If Verde can't end everything in time, the message isn't sent and the chat says
  why.
- A paired device that may only work supervised ends nothing in a chat that keeps
  full access. While something in it is still running with full access, a goal
  included, the device's message isn't sent and says why. The same goes when
  Codex can't tell, as with background commands before 0.140. A message that
  waited for a running turn then stays in the chat, marked as not sent.
- Verde does this only in the Codex it started itself. In one you started, the
  chat tells you once that something may still be running with full access.

## Claude Code

Install [Claude Code](https://docs.anthropic.com/en/docs/claude-code) and log in
on your machine. Verde talks to the local runtime through Anthropic's Claude
Agent SDK — there is no Verde-side authentication. Make sure the Claude Code
binary and `node` are both reachable from the shell environment Verde was
launched from. Packaged Verde installs include the provider bridge; Verde runs
it with the Node.js executable found on `PATH`.

## OpenCode

Install [OpenCode](https://github.com/anomalyco/opencode) and verify `opencode`
is on `PATH`. Verde starts `opencode serve` on demand when an OpenCode thread
begins.

In a **Supervised** thread OpenCode asks before everything except reading and
searching: each request becomes an approval card in Verde, also those of its
sub-agents and those for connected tools. Reading a `.env` file asks by OpenCode's
default, and so does any file outside the project; searching inside the project
covers `.env` files without asking. What your own OpenCode settings refuse stays
refused, and what they allow is still asked for. In a supervised thread OpenCode
puts its questions in its reply, and goes without its tools for automations, other
sessions and new worktrees, which have no approval of their own.

Verde sets these rules on the OpenCode session at every turn and lifts them when
you switch to **Full access**; your OpenCode settings files are not changed. If
OpenCode doesn't confirm the rules, Verde doesn't send the message and the chat
says why. Switching an existing thread needs OpenCode 2.0.4 or newer.

If you answered a request with *always* in OpenCode itself, OpenCode keeps that
answer for the project and doesn't ask for it again, in Verde either.

OpenCode does not have a Codex-style speed tier concept, so the **Speed** row is
hidden when OpenCode is selected.

## Cursor

Install the [Cursor CLI](https://cursor.com/docs/cli/installation), make sure
`agent` is on your `PATH`, and authenticate:

```bash
agent login
```

`CURSOR_API_KEY` is also supported for headless environments where interactive
login is not possible. Verde talks to the Cursor ACP server (`agent acp`) over
its native protocol.

Cursor models that advertise fast-mode support show **Default** and **Fast**
under the **Run** pill. The row is hidden for Cursor models without that
capability.

## Pi

Install the [pi coding agent](https://pi.dev) and verify `pi` is on `PATH`.
Verde drives pi in its programmatic RPC mode (`pi --mode rpc`, JSONL over
stdio), starting one process per turn and resuming the same pi session for
follow-up turns, so `pi` in a terminal sees the same project sessions.

Pi authenticates against model providers through its own configuration
(`pi login`, or API keys in pi's settings) — there is no Verde-side
authentication. The readiness check reports **Sign-in needed** when the model
provider currently selected in pi is not authenticated.

The default model entry, **Default (pi config)**, defers to the model
configured in pi itself; the model picker also lists every model pi reports as
available, using pi's `provider/model` refs. Reasoning levels map one-to-one
onto pi thinking levels (low through max). Pi has no Codex-style speed tier,
so the **Speed** row is hidden.

Existing pi sessions for the imported project can be imported as Verde threads
(pi stores them per project directory). Pi does not use Verde's slash-command
surface yet.

To use the interactive TUI instead, open the current Pi thread with **Open
Current Thread in TUI**, or launch `pi` in a terminal pane.

## FX

Install [fx](https://fx.sh) with its setup script and authenticate against
Vercel AI Gateway:

```bash
curl -fsSL https://fx.sh/setup.sh | bash
fx login
```

Verify `fx` is on `PATH` from a normal shell. Desktop launches often miss the
installer location, so Verde also looks for `~/.local/bin/fx`. Verde drives fx
through its Agent Client Protocol server (`fx acp`), starting one process per
turn. The readiness check reports **Sign-in needed** until fx has a usable
credential for its active provider: `fx login` (Vercel AI Gateway),
`fx login codex` (ChatGPT subscription), or `fx login grok`.

The default model entry, **Default (fx config)**, defers to the model
persisted inside fx itself; the model picker also lists every model fx
reports through ACP `configOptions` for its active provider. With current fx
(tested with 0.0.16), Verde reads each model's reasoning tiers (Low through Max) and Fast
lane from the same options, shows the effort and **Fast** controls only where
the model offers them, and applies them to the fx session before each turn.
**Default** leaves fx's own reasoning effort unchanged; fx's `ultra` tier is
not offered. fx's permission modes (Auto, Ask, Full access) are left as you
set them in fx, because switching them over ACP also changes fx's saved
setting. Image attachments are forwarded when the
ACP session advertises image support; fx 0.0.8 and later advertise it and
reject any single image above 3.75 MiB, which Verde reports as the failed
turn's message. FX does not use Verde's slash-command surface yet, and
existing fx sessions cannot be imported as Verde threads yet.

To use the interactive TUI instead, open the current FX thread with **Open
Current Thread in TUI**, or launch `fx` in a terminal pane.

## Grok Build

Install Grok Build using its
[official setup guide](https://docs.x.ai/build/overview#install) and make sure
`grok` is on the `PATH` inherited by Verde, then run `grok login` once. Verde
drives Grok through its Agent Client Protocol server (`grok agent stdio`),
starting one process per turn and resuming the same grok session for
follow-up turns, so `grok --resume` in a terminal sees the same threads. The
readiness check reports **Sign-in needed** until `grok login` has cached a
token.

The default model entry, **Default (grok config)**, defers to the model
persisted in grok itself; the model picker also lists every model grok
reports (Grok 4.6, Grok 4.5, …). Reasoning levels map onto grok's reasoning
efforts (low through extra high; there is no `max`). Grok has no speed tier,
so the **Speed** row is hidden. Image attachments are forwarded to Grok;
note that grok drops images smaller than about 512 pixels total without
reporting an error. Grok loads
Verde's MCP server from its own global config, so tool calls appear as
command rows in the transcript. Existing grok sessions cannot be imported as
Verde threads yet.

Grok's own slash commands run through Verde's composer: the picker lists the
built-ins (`/compact`, `/context`, `/session-info`, `/always-approve`,
`/feedback`, `/review`, `/implement`, `/design`, `/deep-research`, `/goal`,
`/loop`, `/workflow`, `/plugins`, `/hooks-list`), and any other command or
installed skill grok advertises (for example `/figma-use` or `/omarchy`) is
forwarded as typed. Verde sends the `/name args` text as a prompt turn, grok
resolves it, and the reply lands in the thread as a system row. Commands follow
the chat's **Access**; see [Chat](/docs/chat#configure-a-run).

If Verde cannot find it, open `Ctrl+Shift+P` and run **Set Up Grok Build**.
To use the interactive TUI instead, use **Start New Grok TUI** or:

```bash
verde live agent open --provider grok
```

Verde checks `PATH` without running Grok and launches managed sessions with
`grok --no-auto-update` so an update check cannot disrupt the PTY. A managed
launch also attempts to install Verde's isolated personal status hook. You can
manage it explicitly in **Settings → Status pip hooks** or from the CLI:

```bash
verde integrations install grok --global
verde integrations remove grok --global
```

The hook lives at `$GROK_HOME/hooks/verde-notify.json`, defaulting to
`~/.grok/hooks/verde-notify.json`, and remains inert unless Grok inherited a
Verde terminal identity. It reports idle, working, waiting, done, and error
activity to the pane and sidebar. After a session completes, Verde also
best-effort synchronizes Grok's generated session title when its summary file
becomes available.

## Antigravity

Install Google's Antigravity CLI with its
[official installer](https://antigravity.google/docs/getting-started?tab=cli)
(`curl -fsSL https://antigravity.google/cli/install.sh | bash`; it places `agy`
in `~/.local/bin`), then sign in once: run **Sign In to Antigravity** from
`Ctrl+Shift+P` (it runs `agy login` in Verde's provider setup terminal),
use the provider's **Sign in** action in Settings, or run `agy login`
yourself. Verde drives Antigravity through its Agent Client Protocol server
(`agy acp`), starting one process per turn and resuming the same conversation
for follow-up turns. ACP session ids are Antigravity conversation ids, so
**Open Current Thread in TUI** runs `agy --conversation <id>` on the same
conversation. Existing agy conversations cannot be imported as Verde threads
yet.

The default model entry, **Default (agy config)**, defers to the model agy
saved for the conversation; the picker also lists every base model agy
reports (for example Gemini 3.8 Flash). Each model's thinking levels (Low,
Medium, High) appear in the separate **Reasoning** row, and **Default** keeps
agy's current level. agy itself serves a model and level as one id
(`gemini-3.8-flash-low`), so Verde switches with ACP `session/set_model` to the
matching id, and only to one agy currently lists. Antigravity has no speed
tier, so the **Speed** row is hidden. Image attachments are forwarded. **Full access** threads
start `agy acp --dangerously-skip-permissions`; supervised threads route each
tool permission request to Verde's approval card. If agy reports that the
signed-in Google account has no Antigravity license (`#3501`), Verde shows that
as an error message instead of a reply. Sign in with an eligible account and
retry.

Antigravity's slash commands (`/goal`, `/compact`, `/schedule`, `/browser`,
`/plan`, installed skills, …) come from the list agy advertises over ACP. Verde
sends the `/name args` text as a prompt turn and agy resolves it.

Turning on Verde MCP adds a `verde` entry to Antigravity's global
`~/.gemini/config/mcp_config.json`, which both `agy` and `agy acp` read.
To use the interactive TUI, run **Start New Antigravity TUI** (or **Set Up
Antigravity CLI** when `agy` is missing) from `Ctrl+Shift+P`, or:

```bash
verde live agent open --provider antigravity
```

A managed launch also installs Verde's status hook. You can manage it in
**Settings → Status pip hooks** or from the CLI:

```bash
verde integrations install antigravity --global
verde integrations remove antigravity --global
```

The hook is a single `verde-notify` entry in `~/.gemini/config/hooks.json`,
merged next to your own named hooks. It runs only when agy inherited a Verde
terminal identity, and reports working (`PreInvocation`), done (`Stop`), and
error (a `Stop` with an `ERROR` reason) to the pane and sidebar.

## Muse Code

Install Muse Code with its installer and sign in once:

```bash
curl -fsSL https://dev.meta.ai/install.sh | sh
muse login
```

Setting `META_API_KEY` also counts as signed in. Verify `muse` is on `PATH`
from a normal shell; Verde also looks for `~/.local/bin/muse`. The readiness
check reports **Sign-in needed** until `muse login` has saved a Meta
credential or `META_API_KEY` is set.

Verde drives Muse through the Muse Session Protocol that `muse serve` exposes
(newline-delimited JSON-RPC over stdio), starting
`muse serve --trust-workspace` once per turn and resuming the same Muse
session for follow-up turns. **Full access** threads add `--disable-sandbox`.
Supervised threads run with Muse's **Ask me** permissions, whatever your own Muse
default is, and each approval request Muse sends becomes an approval card in Verde.
Each supervised thread has a temporary folder of its own. On Linux Muse sees it as
`/tmp`, and it runs commands it considers safe inside its sandbox without asking. A
project directly in `/tmp` stays available; the rest of the computer's `/tmp` isn't
visible. Some things don't work there, even after you approve them: `sudo` and other
programs that need root's rights (`pkexec`, rootless Podman, AppImages), X11 programs,
an SSH agent or `tmux` session whose socket is in the computer's `/tmp`, and seeing
which program outside the chat uses a port. Use a terminal or a **Full access** thread
for those.
This needs `bwrap` (Bubblewrap) and a system that allows it. On macOS, on Linux where
that doesn't work, and for a project deeper inside `/tmp`, Muse asks before every
command instead; its file tool can still write to the computer's temporary folder
without asking. Verde removes a thread's temporary files about a week after its last
message.
Verde sets these permissions at every turn, also after you switch a chat from full
access. If Muse doesn't confirm them, Verde doesn't send the message and the chat
says why. Supervised threads need Muse 1.4.9 or newer; after an update, a stopped
chat goes on where it was.

The model picker lists the models Muse reports (for example `muse-wonder-1.0`,
the default, and `muse-ember-1.0`); some require a Muse Code Power or Maximum
subscription. Reasoning levels map onto Muse's reasoning efforts. Muse has no
speed tier, so the **Speed** row is hidden. Image attachments are forwarded.
Muse cannot be steered mid-turn: `Tab` queues the message as the next turn.
Muse does not use Verde's slash-command surface yet. When Verde MCP is on,
Verde passes its MCP server to each Muse session.

To use the interactive TUI, run **Start New Muse TUI** from `Ctrl+Shift+P`, or
**Open Current Thread in TUI**, which runs `muse resume <id>` on the same
session. Muse does not expose third-party hooks yet, so Verde reads Muse's own
local session events to drive the pane and sidebar status; there is nothing to
install.

## Amp

Install [Amp](https://ampcode.com) and make sure `amp` is on your `PATH`. Amp
is **TUI-only**: it does not appear in the chat composer's provider switcher.
Instead, launch it from the command palette (`Ctrl+Shift+P` → **Start New Amp
TUI**) and Verde opens the `amp` CLI in a new embedded terminal pane in the
current workspace.

To wire Amp into the sidebar's live status pips, install Verde's Amp plugin:

```bash
verde integrations install amp --global
```

That writes a small lifecycle plugin to `~/.config/amp/plugins/verde-notify.ts`
which reports `working` / `done` / `error` to the pane's status pip as the
agent runs (only when Amp is running inside a Verde pane). You can also toggle
it from the settings modal under **Status pip hooks**, and remove it with
`verde integrations remove amp --global`.

## Custom ACP agents

Any agent that speaks the [Agent Client Protocol](https://agentclientprotocol.com)
(ACP) over stdio can run in Verde's native chat panes — the same kind of
command you would register as a custom agent server in Zed. Install and sign
in to the agent with its own tooling first; Verde only launches it.

Open **Settings → Providers**, find the **Custom ACP agents** card, and choose
**Add custom agent**. The form asks for:

- **Name** — shown in the model picker.
- **Command** — the full command line that starts the agent's ACP server.
  Words split on whitespace with shell-style quoting (`'…'`, `"…"`, `\`), but
  nothing is expanded: no `~`, variables, globs, or pipes.
- **Environment** — optional `KEY=VALUE` pairs added to the agent's
  environment.

Saving writes the list to `chat.custom_acp_agents` in `verde.json` right away,
and the daemon reads it on every turn, so edits apply to the next message
without a restart. You can also edit the list by hand:

```json
{
  "chat": {
    "custom_acp_agents": [
      {
        "id": "my-agent",
        "name": "My Agent",
        "command": "my-agent",
        "args": ["acp"],
        "env": { "MY_AGENT_LOG": "debug" }
      }
    ]
  }
}
```

| Field     | Required | Meaning |
| --------- | -------- | ------- |
| `name`    | Yes      | Display name. If it is missing, `id` is used instead. |
| `command` | Yes      | Executable name looked up on `PATH`, or a path to the executable. |
| `args`    | No       | Array of string arguments. |
| `env`     | No       | Object of extra environment variables; every value must be a string. |
| `id`      | No       | Stable slug of lowercase letters, digits, `-`, and `_` (up to 48 characters). When it is missing, invalid, or already used, Verde derives one from `name` (`My Agent` → `my-agent`, then `my-agent-2`). |

Verde keeps up to 32 agents. An invalid entry (no name, no command, or a
wrongly typed field) is skipped with a warning in the log instead of hiding
the others. Editing an agent in Settings keeps its `id`, so existing threads
stay bound to it.

Each agent appears in the model picker under **Custom ACP**. A thread stores
the agent as its model ref, `<agent-id>` or `<agent-id>/<model>`; Verde sends
the part after the first `/` to the agent through ACP
`session/set_config_option` (`model`), and a bare `<agent-id>` keeps the
agent's own default. For example, set `chat.default_provider` to `custom_acp`
and `chat.default_model` to `my-agent` to start new chats with that agent.

Custom agents run one process per turn. Follow-up turns resume the ACP session,
so the agent must support ACP session loading or resuming; otherwise only the
first turn of a thread works. Image attachments are forwarded when the agent
advertises image support, the agent's own slash commands are forwarded as
typed, and Verde MCP is offered to agents that accept HTTP MCP servers. Custom
agents cannot be steered mid-turn (`Tab` queues the next turn), have no
terminal TUI profile or **Open Current Thread in TUI** action, and do not
appear on the **Connect an AI provider** screen. Verde reports the provider
ready when at least one configured command resolves; it does not launch the
agent to check sign-in, so authentication problems show up as the turn's
error.

## Models and run settings

The searchable model picker groups models by provider, marks defaults, and
supports `Ctrl+1` through `Ctrl+9` for its visible results. OpenCode, Claude
Code, Cursor, Pi, FX, Grok, Antigravity, and Muse model lists are loaded from the installed provider; Codex
uses Verde's supported model list. The **Custom ACP** group lists one entry
per configured custom agent.

Before a new thread sends its first message, choosing a model can also switch
the provider. Once the transcript has started, the provider is locked to keep
the provider session consistent. The **Run** pill contains only controls the
selected provider/model supports: reasoning, **Default/Fast** speed, and
**Supervised/Full access** permissions. See [Chat, models & runs](/docs/chat)
for the complete behavior.

To run several providers side by side, create additional chat threads (one per
provider) and tile them in the same workspace. Each thread keeps its own
provider, model, and transcript; the layout is shared.

## Driving provider CLIs from terminal docks

You can also launch any provider's TUI directly inside a terminal pane — useful
when you want the agent's native UI rather than Verde's chat surface. The
command palette (`Ctrl+Shift+P`) has a **Start New … TUI** entry for each of
Codex, Claude, OpenCode, Cursor, Grok, Antigravity, Muse, and Amp, plus **Open Current Thread in TUI**
entries that promote a running GUI chat thread — including Pi, FX, Grok, Antigravity, and Muse —
into that provider's terminal TUI. Launch `pi` in a terminal pane for a fresh
Pi TUI, or run any other agent CLI the same way in a plain terminal pane.
Custom ACP agents have no TUI action. Right-clicking inside a terminal offers configured custom launch profiles
and pane actions; use the palette or CLI for built-in provider TUI actions.

From the CLI:

```bash
verde live agent open --provider codex
verde live agent open --provider grok
verde live process restart --name codex
```

The first two commands open managed provider TUIs without requiring a
`verde.toml` entry. Verde detects Grok from `PATH` without running it, offers a
setup-guide action when it is absent, and launches it with `--no-auto-update`.
The last command launches or restarts a Codex agent declared in your
`verde.toml` `[agents.<name>]` table. See [Configuration & state](/docs/config) for the
stack schema and the [CLI reference](/docs/cli) for the full command surface.

## Usage and plan-limit coverage

Verde separates **account plan limits** (read turn-free when a provider exposes
them) from **local measured usage** (tokens and costs reported by Verde chat
turns on each machine). Terminal sessions are not included in measured totals,
and Verde never invents prices for providers that do not report cost.

| Provider    | Plan limits & resets | Measured tokens per turn | Cost reporting |
| ----------- | -------------------- | ------------------------ | -------------- |
| Claude Code | Yes (5-hour, weekly, model-scoped, extra usage, pace) | Yes | Estimated |
| Codex       | Yes (primary/secondary, extra meters, credits) | Yes | Not reported |
| OpenCode    | Not supported | Yes | Estimated |
| Pi          | Not supported | Yes | Estimated |
| Antigravity | Yes (buckets & tier) | Unavailable | Unavailable |
| FX          | Yes (AI Gateway, ChatGPT plan via FX, Grok) | Unavailable | Unavailable |
| Grok Build  | Plan tier only | Unavailable | Unavailable |
| Muse Code   | Not supported | Unavailable | Unavailable |
| Cursor      | Not supported | Unavailable | Unavailable |
| Custom ACP  | Not supported | Unavailable | Unavailable |

## Troubleshooting provider auth

If prompt sending fails, check in this order:

1. **Is the provider installed?** `which codex`, `which opencode`, `which agent`, `which pi`, `which fx`, `which grok`, `which agy`, `which muse`, etc. (for a custom ACP agent, its configured `command`), from the shell Verde was launched in. GUI launches on some platforms inherit a different `PATH` than a terminal — relaunch Verde from a terminal if you suspect this.
2. **Is the provider authenticated?** Re-run the provider's login command (`codex login`, `agent login`, `fx login`, `grok login`, `agy login`, `muse login`, `pi login`, etc.) and confirm credentials are still valid.
3. **Is the project imported?** Verde runs the provider against the imported project directory. A provider CLI in a different working directory will not see the same files.
4. **Check the logs.** Provider helper stderr is written to the runtime log alongside Zig panics. On Linux:
   ```bash
   tail -f ~/.local/share/verde/Native/logs/verde.stderr.log
   ```

For broader install and runtime issues, see [Troubleshooting](/docs/troubleshooting).
