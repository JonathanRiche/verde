---
title: Chat, models & runs
description: Provider readiness, searchable model selection, run controls, follow-ups, approvals, and transcript tool-call groups.
section: Workspace
order: 3
slug: chat
---

## Connect a provider

Verde checks the GUI-chat providers—Codex, Claude Code, OpenCode, Cursor, Pi,
FX, Grok Build, Antigravity, and Muse Code—when the app opens. If none is ready, the **Connect an AI
provider** screen reports one of these states for each provider:

- **Ready** — the CLI is installed and authenticated.
- **CLI not found** — install the provider and make sure its executable is on
  the `PATH` inherited by Verde.
- **Sign-in needed** — run the provider's login flow, then return to Verde.
- **Could not verify** — the readiness check failed or timed out.

After installing or signing in, choose **Check again**. **Not now** dismisses
the screen without changing provider configuration. Amp is not listed because
it runs as a terminal TUI rather than a native chat provider. Custom ACP agents
are not listed either; add them under **Settings → Providers** (see
[Custom ACP agents](/docs/providers#custom-acp-agents)).
See [Provider setup](/docs/providers) for the exact install and login commands.

## Choose a provider and model

Create a chat with the workspace pencil—or `Ctrl+B`, then `c` when prefix mode
is enabled—then open the model pill in the composer. The
picker has a provider rail, model search, default-model badges, and `Ctrl+1`
through `Ctrl+9` shortcuts for the visible results.

Before the first message is sent, selecting a model from another provider also
switches the thread's provider. Once a thread has messages, its provider is
locked so the transcript and provider session stay consistent; create another
thread to use a different provider.

Verde loads the available models from OpenCode, Claude Code, Cursor, Pi, FX,
Grok, Antigravity, and Muse at runtime. Codex models come from Verde's supported model list,
and each configured custom ACP agent appears as one entry under **Custom ACP**. A
provider that is missing or signed out remains visible with a readiness hint
instead of silently accepting a prompt it cannot send.

## Configure a run

The **Run** pill groups the settings that affect the next agent run:

- **Reasoning** appears only when the selected provider and model expose a
  reasoning-effort control.
- **Speed** appears for Codex and for Cursor models that support fast mode.
  Choose **Default** or **Fast**.
- **Access** is always available. **Supervised** limits what the agent does
  without asking; how much depends on the agent, see below. **Full access** lets
  the agent run commands without asking first.

For Claude, **Default** is always the current Opus (Opus 5.6 with Claude Code
2.1.354 or later). It does not follow your Claude plan's default or the model in
`~/.claude/settings.json`; pick Sonnet or a pinned version such as Opus 5.5
yourself if you want one.

Pi doesn't ask, even when set to **Supervised**, and with a custom agent it is up
to the agent. OpenCode asks before everything except reading and searching. Codex
works in the chat's folders without asking, and asks when it needs more. It can
use Verde's own tools without asking, too.

For some agents, files in the project or your own settings also decide what runs
without asking. Verde looks before each message in a supervised chat, and says
what it found in a **Supervised chat** line in the chat, once until it changes.
For Claude, Verde leaves the project's settings, skills, agents, commands and MCP
servers out while one of them can approve commands or start programs.

If a custom agent, Antigravity, Cursor, fx, Grok or Muse passes on a request from
another of its sessions, Verde always asks you, even with **Full access**. The
card says that it comes from another session.

Slash commands of the agent follow **Access** as well, but they can't ask you.
What would need your approval is refused, and the answer says what it was. Ask for
it in a normal message instead.

A chat that an agent opens gets at most the access of the chat that opened it, so
a supervised chat can only open supervised ones, and none with OpenCode, Pi or a
custom agent. This also holds for the chats of schedules an agent creates. See
[scheduled tasks](/docs/cli#scheduled-tasks) for how to change the access of one.
On Linux this also holds for what a supervised chat left running, such as a
background command, as long as there is a systemd user session. Without one, as in
most containers, and on macOS and Windows there is an exception for now: something
left running can sometimes still open a chat or add a schedule with full access
after the chat has finished its turn.

Access is saved per thread. A change made while a turn is running, on any
device, is kept when the turn ends, and messages that are already waiting then
run with the new access. After a switch from **Full access** to **Supervised**,
the running turn keeps full access until it ends, and the chat says so. What you
send in the meantime doesn't steer it but waits and goes out supervised.
Reasoning and speed options can change when you switch models because not every
provider exposes equivalent controls.

## Send, steer, and stop

Press `Enter` to send the composer. While an agent is working, type another
message and press `Tab`: Codex, Claude Code, Pi, and FX (0.0.13 or later, text only)
try to steer the active turn, while OpenCode, Cursor, Grok, Antigravity, Muse, and custom
ACP agents queue the message as the next turn.
The pending message stays pinned above the composer. Double-click that pin to pull it back
into an empty composer for editing, then press `Tab` to queue it again.

### Ask while it works

To ask something without steering the task, press `Ctrl+Enter` (`Cmd+Enter` on
macOS) while the agent works. A separate reply answers your question and the
running turn carries on. In the phone apps, hold **Send** and choose to ask. It
is text only. The desktop app offers it for chats on the same computer, not on a
connected host. Turn it off with **Settings → Chat → Allow mid-task replies**.

### Stop, drafts, and restarts

**Stop** aborts the active run. In Claude Code chats it also ends the command the
agent was waiting for, such as a build. In Codex chats that depends on the Codex
version: with 0.146.0 the command ended too, but with 0.115.0, 0.125.0, 0.179.0
and 0.180.0 it kept running. A server or other command the agent left running in
the background keeps running, except on Windows, where Claude Code's background
commands end too. Verde keeps the draft with its thread,
so changing panes does not discard unfinished text. Drafts — including staged
image attachments — persist with the thread across pane switches and app
restarts.

Runs are owned by Verde's session daemon rather than the window: once a send
is accepted, the turn keeps running and its transcript lands durably even if
the desktop app is closed or restarted mid-turn. If the daemon itself stops,
for example after a crash or a reboot, interrupted turns continue when it starts
again, up to two tries each. If the agent hadn't begun to answer, it gets your
message again. Turn that off with **Settings → Chat → Auto-resume
interrupted chats**. If only the agent stops, for example because it crashed or
ran out of memory, the turn shows as failed and you can send again.

The same paths are scriptable with `verde live chat send`, `followup`, `stop`,
and `draft`, and are exposed to agents over MCP (including daemon-direct
`read_chat_thread` and `queue_chat_followup`). See
[CLI reference](/docs/cli#chat-control).

## Attach images and mention files

Paste an image with `Ctrl+V` (`Cmd+V` on macOS) while the chat composer owns
focus. Verde stages it above the composer instead of converting it to text.
Paste again to attach multiple images, remove individual previews before
sending, and click a transcript image to open its full-size preview. Staged
attachments are persisted with the thread's draft, so they survive switching
threads or restarting the app, and sent images remain viewable in the saved
transcript.

Codex, Claude Code, OpenCode, Pi, Grok, Antigravity, and Muse accept local image attachments.
Cursor, FX, and custom ACP agents accept them when their ACP session advertises image support.

To reference a workspace file, type `@` followed by part of its name or path.
Verde searches the imported workspace, shows up to eight matching files, and
inserts the selected relative path into the prompt. Use the arrow keys and
`Enter`, or click a result.

## Image and video previews

When a message links to an image or video file in the workspace, a thumbnail
appears under it. Click it to open the file. MP4s play inside the web client and
the phone apps; the desktop app shows a poster and opens the video in your
system player. Posters and WebP previews on the desktop need `ffmpeg` (macOS can
use Quick Look instead). Without it a video still gets a plain tile you can
open.

A video attached to a message, up to 25 MB, can be played from the message on
every device. The computer that runs the chat keeps it for 90 days. That computer
needs Verde v0.1.134 or later; videos sent before it updated are not kept.

## Start from a GitHub issue

In the desktop app, run **Start from GitHub issue…** from the command palette
(unbound by default; `keybinds.start_from_issue`) to pick an issue of the
workspace's GitHub repository, or type `/issue 123` (a number,
`owner/repo#123`, or an issue URL) in the composer. Pasting a GitHub issue or
pull request URL attaches it as well. When you send, the issue's text is added
to your message, framed as text written by GitHub users, and the chat is
linked to the issue: the pane header shows the link, and a pull request opened
from that chat gets a `Closes #N` line. Verde reads issues through the GitHub
CLI (`gh`) on the machine running Verde, and only from the workspace's own
GitHub remotes. The web client has the same picker; the phone apps do not yet.
From the shell, use `verde live issue list|view` and
`verde live chat send --issue`. GitHub is the only tracker supported.

## History and provider threads

Each workspace ends with a **History · N** row in the expanded sidebar. It
opens the command palette scoped to that workspace's saved chats, grouped into
**Today**, **This week**, and **Older**. Search there to find a thread, press
`Enter` to open it in an existing chat pane, or `Ctrl+Enter` to open it in a
new pane. Press `Tab` on a result for thread actions.

Right-click a workspace—or use `Ctrl+Shift+P`—to import an existing Codex,
OpenCode, Claude Code, or Pi provider thread. The import dialog lists recent
provider sessions and also accepts a provider thread ID. Cursor, FX, Grok,
Antigravity, Muse, and custom ACP thread import is not supported yet.

Imported and Verde-created provider threads can be refreshed with **Sync
thread** when they have a provider thread ID and no request is running. The
same thread menu can open a linked thread in its provider TUI, return a TUI
thread to chat, or archive the thread. Archiving removes it from the active
sidebar without deleting its persisted transcript.

## Rewind to an earlier message

In a Claude chat in the desktop app, hover one of your messages and choose
**Rewind to here…**, or run **Rewind current chat to an earlier message** from
the command palette. The sheet lists the messages the rewind removes and every
file the chat changed since then. Only files still exactly as this chat left
them can be restored; anything you or another chat changed since is kept as
it is. Pick **Conversation only** to leave every file alone, or tick **Put this
message back in the composer** to edit and resend it. Rewinding never touches
commits, the index, or branches, and git-ignored files are not tracked. The
transcript then shows an **Undo rewind** row, which works until you send your
next message.

Rewind is available for Claude chats only; chats with other agents cannot be
rewound yet. Messages sent before Verde v0.1.131 cannot rewind the
conversation, and turns without saved file copies keep their file changes.
The web client and phone apps cannot rewind.

## Commit changes from a chat

When a chat has changed files in a git repository, its header shows a git
button. Its menu offers **Commit…**, and **Commit & push** when the repository
has a remote. **Commit…** lists the files and lets you write a message, or uses
the one Verde writes for you. The **Changes** view in the right side panel has a
**Commit…** button too.

### Signed commits

Commits you make with Verde's buttons aren't signed, even if you have switched
signing on in git with `commit.gpgSign`. If you need signed commits, choose one
of these:

- **Sign it afterwards, before you push.** Commit without
  pushing, then run this in a terminal in that repository:

  ```bash
  git commit --amend --only -S --no-edit
  ```

  It signs the latest commit with your usual key and keeps its message. Run it
  after each commit, because it doesn't sign earlier ones. `--only` keeps
  anything else you have staged out of the commit.
- **Commit in a terminal instead.** A terminal pane works too. There, git
  follows your signing settings.

If the commit is already pushed, signing it replaces it with a new one, so you
would have to force-push.

## Plan usage and limits

**Settings → Usage** (or **Show usage** in the command palette) lists each
installed provider's plan limits, such as the 5-hour and weekly windows, with
reset times, exactly as the provider reports them. Verde reads Claude and
Codex limits without starting a model turn; for other providers the page says
why it cannot read them. In Claude and Codex chats, `/usage` still asks the
provider directly.

## Approvals and input requests

Providers can pause a run for approval. Verde renders the request in the
transcript and lets you approve or deny it without leaving the chat pane.
Codex MCP yes/no confirmations use this same approval surface. Structured MCP
forms are not supported yet; Verde marks the input request unsupported and
declines it rather than guessing an answer.

Agents can't approve their own requests or those of chats they didn't start.
A companion, or a chat running on Claude, Codex (0.146.0 or newer, on Windows
0.149.0), Grok, Cursor, Antigravity, fx or Muse, can answer for the chats it opened itself while it is working, and for the
chats opened by a schedule or routine it made. Stopping a chat that waits for an
approval ends its request, so the same applies: only you, or the chat that
started it, can stop it then.

**Full access** reduces command approvals, so use it only for workspaces and
instructions you trust.

## Tool-call groups

Consecutive tool calls collapse into a summary row showing the number of calls
and their completed, failed, or running state. Click the row to inspect the
individual calls. The row names a failure even while it is closed. A row you open
yourself stays open when you leave the chat and come back, until Verde restarts.

Choose the default under **Settings → Transcript → Tool call groups**:

- **Collapsed** — start every group and call closed, including failed ones.
- **Expanded** — start each group open.
- **Remember last** — reuse the last state you chose. Failed groups still open.

The same preference is available as `transcript.tool_call_groups` in
[`verde.json`](/docs/config#verdejson).

## Skills an agent used

When an agent opens a skill (a `SKILL.md` file), the transcript shows a **Using
skill** chip with the skill's name, once per turn. It stays visible while the
tool calls are closed. Click it to read the skill, or, for one of the companion's
own skills, to open it in the companion's **Skills** tab. A skill that belongs to
another companion shows its name only.

Chips appear for turns run by Verde v0.1.136 or later on the computer the chat
lives on.

## Design feedback from the browser

For UI work, Design Mode can select an element or region in the browser and
send its DOM context—and, where supported, a screenshot—straight to a chat or
terminal agent. See [Design Mode](/docs/design-mode).
