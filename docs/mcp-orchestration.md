# MCP chat orchestration

Verde records delegated chats and per-turn tasks in the session daemon. The
parent pane's **Linked chats** drawer lists the latest status of each child.
Clearing a row hides that link; it does not cancel work, delete the conversation,
or turn off completion delivery. The panel sits above the composer, fits its
content up to three visible rows, and scrolls longer lists. The composer keeps
its full width. Small panes use an expandable overlay.
Drawer expansion is a GUI-session preference; links and hidden rows are durable.
Child threads use the same drawer to show **Parent chat** (or **Parent chats**)
above their children. Parent rows show the saved title and provider and open
the parent conversation. These reverse links survive clearing the parent's
child row. The collapsed drawer uses the same expand chevron for all chats.
The `chat.links.list` result includes a separate `parents` array.

## Native parents

Pass the parent's `local_thread_id` as `parent_thread_id` to `open_chat` or
`send_chat_message`. Native turns receive their workspace, thread, and turn IDs
in their execution context. Verde also recognizes structured Verde MCP tool
results in provider streams and attaches the returned child to the executing
parent. This fallback depends on the provider exposing tool-result content.

### Effort

Agents should choose an explicit effort for every chat they open: low or medium
suits most work, high suits complex work. `open_chat` takes `reasoning_effort`,
or `reasoning_variant` for OpenCode and Cursor. A value the model does not
support is refused with the valid ones. When neither is passed the chat runs on
Auto. The result then carries a `reasoning_note`, and `reasoning_choices` always
lists the valid values.

To change the effort of a chat it started or orchestrates, an agent passes the
same field with its next `send_chat_message`, plus its `parent_thread_id` or
`caller_token`. The change applies to that turn and stays with the chat. If the
chat is busy, the change waits for the queued turn; the running turn keeps its
effort. Chats the agent does not run are refused, as are companion chats, and a
refused change sends nothing. The CLI equivalents are
`verde live chat open --reasoning <effort>` and `verde live chat send --thread
<id> --reasoning <effort> --parent-thread-id <your thread id>`.

On a paired host, the values are checked against that host's model list.

### Access

A chat an agent opens gets at most the access of the chat that opens it, apart
from the gaps named at the end of this section. From a chat with full access it
has full access; from a supervised chat it is supervised, and so are the chats
it opens itself. What counts is the level of the opener's running turn. The
result's `access_mode` says what the chat got, and `access_note` why.

- `open_chat` takes `access_mode: "supervised"` to ask for less. Asking for more
  than you have is refused with `access_denied`, and no chat is created.
- Supervised doesn't mean that an agent asks before everything it does. Codex
  works inside its sandbox without asking, and asks you when it needs more. If
  Codex doesn't confirm that you are the one who answers, the message isn't sent
  and the chat says why.
- Verde's own tools act outside every sandbox, so Verde itself asks you before a
  supervised chat uses one that acts with your rights, whichever agent works
  there: typing into a terminal, starting and stopping processes, closing a pane
  the chat didn't open, publishing, changing or running schedules, and writing
  into a chat that has full access. The request is an ordinary one in the chat.
  Agents that ask before every tool keep doing so; that question comes first. If
  you allowed an agent Verde's tools for good, it stops asking, and Verde still
  does. Reading, opening supervised chats and reporting need no yes.
  - Each yes counts for one call, with exactly what the request shows: the text,
    the command, the files, the message. An Enter right after an approved text
    belongs to it. If the command of a process changes while you are asked,
    Verde asks again.
  - The background service remembers your yes with the turn. A schedule, a
    message or text for one of its terminals goes through only as the request
    showed it, and uses that yes up. The same call once more asks again, and what
    is left ends with the turn.
  - For a message, the request also names a new name for the chat, another folder
    and other settings than the chat's own. If it has a field that Verde can't
    explain, you can only say no. The chat has the name you know there: a name
    that an agent gave it earlier in the same turn isn't shown.
  - A schedule has one yes for all its runs. The request says so, and shows the
    prompt, how often it runs, the folder, and the chat it writes into with that
    chat's access. If one of these changes while you are asked, nothing is done,
    and Verde asks again at the next call.
  - A run starts only while the schedule is what you allowed. If its chat got
    full access since then, or works in another folder, the run fails and says
    why. Turn the schedule off and on again to allow it as it is. What you change
    in the schedule yourself is allowed. A schedule you made yourself has no such
    check, and neither has one from before this version.
  - Where there is no running turn to ask in, the tool is refused and the agent
    is told what you can do instead.
- The browser is yours and signed in, so Verde asks there too. The request names
  the page and the computer the browser is on.
  - One yes counts for one site (scheme, name and port) in one browser pane until
    the turn ends, or until another agent sends the chat a message in between.
    The first covers reading the page and taking pictures of it. The first click
    or typing asks once more, and a yes there means that the agent may click and
    send anything on that site.
  - A script, a form that is sent, a password or file field, and opening another
    site need a yes each time. The request shows the script, or the full address.
  - If the browser moved to another site while the request was open, nothing is
    read or done, and Verde asks again.
  - A page can send something with any click by a script of its own. Verde can't
    see that beforehand.
  - A picture can also show parts of other sites that the page has built in.
  - The app doesn't keep the pictures it takes for these chats.
  - If the agent's own time for a call is up first, the request goes away, and
    the agent is told to tell you and to call again.
  - A chat with full access isn't asked, and can answer these requests for the
    supervised chats it started. A supervised one can't, and reads only that a
    request is open, not what it says.
- No supervised chat can click at a position in the browser, open one of Verde's
  own pages, or anything that isn't a website, take a lease away from somebody
  else, or put a notice on another terminal. It can have work done in its own
  folder and in the open workspaces' folders, except hidden ones.
  `browser_status` tells it the state and how many tabs there are, not their
  titles and addresses. The same goes for `verde live status`, `verde state
  panes` and `verde core snapshot` when an agent runs them while something
  supervised works. While one of the running chats works for a device that is
  limited to chats, they don't mention the browser's state at all.
- Verde knows its own pages by this computer's names, the paired computers, the
  address its gateway has and the one set up for remote access. At any other
  address, such as a proxy's that hides the name it was called by, only a page of
  the app itself is recognized, by what is in it.
- Only you approve tool requests for the chats that a supervised chat started. It
  can deny one or stop that chat. A chat with full access can still approve.
- What a companion asks you for is yours to answer, in Verde itself: a routine she
  proposes, access to a workspace, more independence. The same goes for a new
  device that asks to be paired. No agent can answer these, with full access
  either.
- What you decide about a companion changes only in Verde itself: her settings, who
  she is, which agent and model she runs on, her skills and memory as you edit
  them. No agent changes these. She keeps her own rules, promises, decisions,
  notes and skills with her own tools, and no other chat can use those for her.
- Agents write to a running turn and stop it with Verde's chat tools, never past
  Verde at the provider.
- On Linux the desktop app asks Verde's background service who sent it a command
  before it does anything, whether that was `verde live` or another program.
  - A supervised chat's agent can have the app show things there. What changes
    something goes through Verde's tools, which ask you. No agent answers a
    request or queues a message there, with full access either.
  - Your own terminal, scripts and agents do there what they always could.
  - While the background service is away, the app waits up to 3 seconds for it.
    Then it still shows things, without texts, and changes nothing.
  - When Verde sees that a supervised chat's agent opened the app, the app only
    does what that agent may, also when you click in it. Close it and open Verde
    yourself. An agent with full access can open Verde for you.
  - A `verde mcp` that has been running since before an update may have to be
    started again with its agent before these tools work.
- A supervised chat can't make or withdraw a pairing code, remove a device or change
  this computer's Connect sign-in. It can still list codes and devices. A chat with
  full access can do these. Only the device itself uses a code, through Verde's
  gateway.
- While something supervised is running, an agent can't do these things with the
  `verde` command unless the command belongs to a run with full access (see
  below). The same goes for a tool call that says neither its chat nor its run,
  while something supervised runs that it could come from. Besides chats that is
  a commit message, pull request text or title that Verde has written, and a
  slash command. The commands of `verde-daemon` follow the same rules.
- This holds back agents that use what Verde gives them. On Linux Verde also goes
  by the process a request comes from, so it covers what a program sends straight
  to the daemon's socket too, and an agent you started yourself keeps full access
  while supervised chats run. What outlives the program that started it is
  recognised by its systemd scope, which needs a systemd user session. Without one,
  as in most containers, only the rules below are left for that. macOS and Windows
  have only those so far.
- Verde can't make Pi and custom agents ask before they act. Where a chat would
  have to be supervised, these are refused rather than opened as supervised in
  name only. OpenCode is refused there as well.
- Every agent that Verde starts gets a random number for its run in the
  environment variable `VERDE_AGENT_RUN`, and everything it starts inherits it.
  The `verde` entries that Verde installs pass the number on, and so do
  `verde mcp` and the `verde` command. An agent whose chat Verde can't tell gets
  the level of its run, also when that has ended. The number says nothing about
  which chat it is, and approves nothing. Codex and OpenCode run all chats in one
  process and have none; they name the conversation.
  - A number this daemon doesn't know gives supervised, for example one from
    before Verde restarted. So does a `verde` command of an agent that Verde
    started without a number, unless it names a conversation of OpenCode's or
    one of Codex's that Verde knows.
  - For a `verde` command without a number every running chat on this machine
    counts, in any workspace and with any agent, so prefer the tools.
  - An agent you started yourself has no number, and Verde's own entry says so. It
    gets the lowest level of the running chats whose agent has no key (see below),
    and full access if none of them is supervised.
  - A tool call through an entry you wrote yourself, which passes on no number,
    gets the lowest level of all running chats, and full access if none is
    supervised. Use the entry Verde installs (Settings), or add the header
    `X-Verde-Agent-Run` with the variable's value and the header
    `X-Verde-Passes-Agent-Run: 1`. A `verde mcp` entry passes the number on by
    itself where the agent hands its environment on.
  - Antigravity can't put a variable into a header, so the entry Verde installs
    for it starts `verde mcp`. Where this computer has no `verde` command that
    stays in its place, the entry has the address, and without the chat's key it
    counts like an entry you wrote.
  - A chat counts until its agent has ended, also after Stop. A key of a turn that
    is over gives supervised.
- If a new chat is supervised only because Verde can't tell who opened it, the
  `access_note` says so, and the chat says it to you once, in its first turn. You
  can change the level in the chat's access menu.
- The new chats of a schedule or routine keep the level its maker had. They
  become supervised for good when a supervised agent changes what the schedule
  does: its prompt, workspace, provider or model. Its name, its time and whether
  it is on don't matter. When a supervised agent runs it by hand, only that
  run's chat is supervised.
- A schedule never keeps a level that is only a guess. If Verde can't tell which
  chat asks and a supervised one it could be is running, creating a schedule or
  changing what one does is refused, and nothing changes. Try again when that
  chat has ended, or create it with `access_mode: "supervised"`. A companion
  passes her `caller_token` to the schedule tools and `propose_routine`, which
  tells Verde who asks also when her agent sends no key.
- A supervised chat can't put a chat or a schedule under another chat that has
  full access, as that one would act on what comes back. It names itself, or no
  parent. Under itself and under supervised chats it opens them as before.
- The user can always change a schedule, and set its level with
  `verde schedule access <id> supervised|full_access`. A schedule the user moves
  to an agent that never asks has full access.
- An agent never raises the level of a chat that exists, and can't move a
  supervised chat to an agent that doesn't ask.
- An open that waits for the user to allow the workspace keeps the level its
  opener had when it asked.
- A message from the user that names no level, or one Verde doesn't know, runs at
  the level its chat has and leaves that as it is. A chat that has none, or is
  new, gets full access. An update of a chat that names no level leaves it alone.
- A message that waits behind a running turn runs at the level its chat has by
  then. A level the user picks with a message is set on the chat when it is
  sent, so whatever the user does last counts. An agent that asked for less than
  the chat has keeps that. A supervised message from a phone stays supervised,
  as the phone may be limited to that, and leaves the chat's own level alone.
- If the user lowers a chat just as an agent's or a waiting message starts, the
  message is supervised too.
- An older Verde ignores the level stored with a schedule and gives its chats
  full access. The level is still there after updating again. A one-time task
  that is supervised with an agent that never asks, which only an older Verde
  leaves behind, doesn't run: at its time it is switched off and says that it
  needs a new time.
- Agents you connected to `verde mcp` yourself, outside Verde's chats, follow
  this rule once they have been restarted.

- A chat that works for a device limited to supervised work gets fewer tools,
  and what it hands on is held to the same limit. See
  [Devices limited to supervised work](serve-pair-connect.md#devices-limited-to-supervised-work).

Nothing changes for chats the user opens in an app or at a shell prompt.
Command-line chats (`verde live chat open`) and schedules (`verde schedule add`)
created by the user without `--access` keep full access even when the desktop
new-chat default is Supervised. The
rule is `packages/desktop/src/daemon/access_level.zig`. It covers opening chats.
What a supervised chat may do with Verde's tools is in
`packages/desktop/src/daemon/action_gate.zig`. Neither can see an agent that
poses as the user (`daemon/approval_policy.zig`) or one started in a terminal.

What a supervised chat leaves running keeps its level when the turn has ended,
for Verde's tools and for the `verde` command. An agent's process says what its
turn had, and the number of its run stands for it. So does one beside the turns,
such as for a title or a slash command. Verde keeps the numbers in memory.
Codex and OpenCode run all chats in one process, so there Verde goes by
the conversation they name in a call and in each shell. A tool call that a
command makes through `verde mcp` counts like a command. This only ever gives an
agent less, and never touches terminals or what the user starts. An older Codex
names a sub-agent only by itself, so once a supervised Codex chat without a key
has run, one that Verde doesn't know counts as supervised.

Completion, failure, cancellation, and approval-needed events enter a durable
outbox. A running parent receives a steering message when its provider supports
steering. Otherwise delivery stays queued until that turn finishes. An idle
parent gets a new turn using its saved provider/model/reasoning settings.
Explicitly stopping the parent disables automatic continuations for its links;
a new user turn or explicit delegation enables them again. Delivery uses stable
event IDs to reconcile retries. Pending events survive a daemon restart.

On startup the daemon continues active chats under their original turn and
task IDs. It passes the saved session ID and a continuation prompt to the
provider. If the session ID had not arrived, or the agent had not begun to
answer, Verde includes the original request. A **Resumed after restart**
transcript entry marks each continuation.
Queued prompts keep their order, and a delegated chat waiting for workers
stays open until its wrap-up.

Automatic recovery stops after two retries per turn. Explicitly cancelled
turns stay stopped. To disable recovery, turn off **Auto-resume interrupted
chats** in Chat settings. Provider actions outside Verde may already have
taken effect before a crash. Check their results before repeating them.

A child blocked on a decision or dependency can call `report_chat_blocked` with
its current `turn_id` and a precise `reason`, then yield. This produces an
immediate status event and a parent notification. The next follow-up is a new
turn. A reported blocker is distinct from a tool approval, which `approve_chat_turn`
and the MCP Tasks input-response mechanism answer.

### Who may answer a tool approval, or stop the chat that asks

The user can always approve, deny or stop, in any Verde app or at a shell
prompt. Stopping a turn that waits for an approval ends its request, so it
follows the same rule. An agent can only answer for a chat, or stop it while it
waits, if it is proven to have started it:

- Verde can tell which chat it is. The daemon gives the agent of each turn a
  random key on that chat's own `verde` MCP connection (`X-Verde-Chat-Key`), so
  there is nothing to pass or to see. A companion's caller token by itself is
  no proof, because any agent that has read it could send it. It counts only
  while the companion has a turn running and only if her agent cannot carry a
  key yet. A call whose key and token name different chats proves nothing.
- It opened that chat itself with `open_chat`, with that proof. Opening is when
  it is recorded, once. A `parent_thread_id`, a link or an existing chat it
  wrote to later proves nothing.
  A companion that first needs the user's permission for a workspace proves it
  when she asks; the chat is hers once the user allows it, also after a restart
  or in a new conversation (`daemon/kept_open.zig`).
- A chat that a schedule or routine opens belongs to whoever is proven to have
  made the schedule, whoever runs it. If another agent changes what it does (its
  prompt, workspace, provider or model), it belongs to that agent, or to nobody
  if that agent proves nothing. The user's edits leave it as it is. Schedules the
  user makes, and those from before this version, belong to nobody: the user
  answers. So does the user for a chat a schedule only writes to, and once the
  maker is deleted. A companion keeps hers in a new conversation.
- It can never answer for its own chat.
- A companion's new conversation can still answer for what an earlier one of
  the same companion opened.

Any other call returns `access_denied` and changes nothing. The approval waits
for the user, and approval-needed events still reach every parent. The rule is
`packages/desktop/src/daemon/approval_policy.zig`, which also lists what it
cannot see, and the proof is kept by `daemon/chat_starters.zig`.

A turn that is not waiting for an approval can be stopped by every agent, as
before; one waiting for an answer to a question card is not waiting for an
approval. The daemon looks at the turn in the same step that stops it, and a
refused stop changes nothing. The rule covers `stop_chat_turn`, MCP
`tasks/cancel`, `verde live chat stop` by turn or pane, and
`verde daemon restart --force` run by an agent. Both commands refuse even the
chat's own orchestrator, because an agent's shell can't prove its chat; its
`stop_chat_turn` tool works. The restart looks for waiting chats before it ends
anything. A chat that only starts to wait during the restart still stops it, and
the refusal then says how many terminals and chats had already ended. Some
agents ask their own questions, or pass on those of an MCP server, as an
approval; those count as approvals.

A key works only while its turn runs, waiting for an answer included (Codex
chats: see below). It ends when the turn is done, fails, is stopped, or the
daemon stops, so a subagent that outlives its turn can no longer prove its
chat: it cannot answer a tool approval, and a chat it opens then belongs to no
agent. Every other tool works as before. The next turn gets a new key and can
answer for everything the chat opened with one. Keys are kept as hashes in
memory (`daemon/chat_keys.zig`).

Claude, Grok, Cursor, Antigravity, fx and Muse chats get a key when Verde's MCP
integration is on for that agent. Claude needs Claude Code 2.1.326 or newer and
Verde's own user-level `verde` entry: where a project or a policy replaces,
restricts or turns off that server, or has a settings file there that is not a
regular file or is over 2 MB, the chat keeps exactly what it has and gets no
key. In those chats, with an older Claude Code and in side replies the user
answers, also for a companion. For OpenCode, Pi and custom agents, and for a
Codex older than 0.146.0 (0.149.0 on Windows), the user answers, unless a
companion passes its caller token while it works. For Amp and terminal agents
the user answers.

Codex chats get a key with Codex 0.146.0 or newer, on Windows 0.149.0, also only
on Verde's own user-level `verde` entry. One Codex process serves all chats and
outlives their turns, so a Codex chat keeps the same key across turns. It works
only while the chat is running, and never for another chat. Unlike a key per
turn, it works again in the chat's next turn, also for a command left over from
an earlier one. It ends with the Codex process or the daemon, and when the chat
is deleted, moves to another workspace, starts a new conversation or changes to
another agent. The next Codex turn then gets a new one. Codex names the
conversation behind each call, and a key shown by another one proves nothing.
The chat's own sub-agents count as the chat where Codex names their session, as
0.179.0 does.

Codex is told to send the key to Verde's own address. It reads its config files
again whenever any chat is resumed, so Verde sends that address along with the
key, and a `verde` written into the project later cannot redirect it. A proxy
can still see the key, as it sees the rest of the request: Codex follows one
from its environment or `~/.codex/.env` even to this machine, unless `NO_PROXY`
names `127.0.0.1`. Verde does not check for that, because it cannot reliably see
which proxy Codex ended up with.

Any other reason to have no key counts against the chat: with a Codex that knows
keys, a caller token by itself proves nothing, since another agent could have
caused it. What a Codex companion loses when her folder's or a project's
`.codex/config.toml` names a `verde` of its own, even with one harmless
setting: she gets no key there. The user then answers for the chats she
started, and chats she opens meanwhile are not recorded as hers, so she cannot
answer for those later either. Everything else she does through Verde works as
before. Her next turn after the entry is gone has a key again. The same holds
while Verde could not lock its connection to Codex; the log says so.

Codex notices an edited `AGENTS.md` and most `config.toml` settings only when it
loads a chat anew. Between turns Verde makes it do so as it always has, and then
gives the chat its key again. That would end a background command that is still
running or a sub-agent that is still loaded, so until those are gone the chat is
left as it is: it keeps its key, and such edits count from the first turn after
that. Codex may keep a finished sub-agent loaded for about a minute. A chat that
Codex loaded without its key, for example for a `/compact` before its first
turn, gets it at the next turn, with the same exception; the user answers until
then. The daemon log says for each turn whether the chat has its key and why
(`providers/codex.zig`, `providers/codex_chat_keys.zig`).

Verde takes caller tokens and chat keys out of what agents say: tool calls and
their results, messages, errors, tool requests, imported history, and messages
an agent sends to another chat. They read `vct1.***`. Replies from the daemon
are checked again, so older rows and transcripts of paired machines show none
either; the rows themselves are not rewritten. Files, diffs, terminals and web
pages are shown as they are (`daemon/secret_text.zig`).

A child that delegates to its own linked chats and yields has not finished its
parent's task. Its task stays `working` and the parent is not woken by the
interim reply. When the child's own crew settles, the child's wrap-up reply
completes the task and is the single done event the parent receives. A
blocker reported during that wrap-up reaches the parent too. Workers' own
results go only to the chat that delegated to them, never to their
grandparent.

`report_chat_milestone` (`turn_id`, `summary`) lets a delegated child post an
explicit milestone to the parent that asked for its work without ending its
turn or task. The parent receives it as a `running` child notification. Use it
for news the parent needs before the child finishes, not for routine progress.

Both reports and `ask_user` speak for a running turn, and reach whoever its chat
works for. So an agent can only name a turn of its own chat; any other returns
`access_denied`, and the agent says it in its reply instead. A turn ID from
earlier in the chat counts for the turn that runs now. Verde knows the chat by
its key, or by the conversation that Codex and OpenCode name. An agent that shows
neither, like Pi or a custom one, reports for a turn of such an agent. While a
supervised one of them is at work, that turn has to be supervised too, as nothing
tells the two apart.

Human messages always go ahead of automatic child notifications in a parent's
queue. A human message steered into an automatic notification turn is always
answered visibly, even when that turn's guidance would allow `<no_reply/>`.

`list_linked_chats` and `clear_linked_chats` expose the same panel operations to
agents. Both require a workspace and parent thread ID. Clear accepts a specific
`link_id`; without one it hides finished rows.

## Structured questions

During a running turn, call `ask_user` with the local thread and turn IDs
from the orchestration prompt. Use a one-element `questions` array for one
question. The following form asks for a format and optional extras.

```json
{
  "thread_id": "thread-1",
  "turn_id": "turn-1",
  "title": "Choose an export format",
  "ask": "How should I prepare the export?",
  "why": "The reporting tool needs the format and extra fields before it can generate the file.",
  "questions": [
    {
      "id": "format", "kind": "single", "question": "Which format?",
      "options": [
        {"id": "csv", "label": "CSV", "recommended": true},
        {"id": "json", "label": "JSON", "description": "Preserves nested fields"}
      ]
    },
    {
      "id": "extras", "kind": "multi", "question": "Which extras should I include?",
      "allow_other": true,
      "options": [{"id": "notes", "label": "Notes"}, {"id": "tags", "label": "Tags"}]
    }
  ]
}
```

A form contains one to five required questions. Use two to ten options
for `single` or `multi`. Omit options for `yes_no` (IDs `yes` and `no`) and
`text`. Use distinct IDs within each list. An explicit `default` array
preselects option IDs. Neither defaults nor recommendations submit a form.

The MCP call waits while the daemon stores the form as a decision.
Only continue on a successful result with `status: "resolved"`. For example,
`result.answers` might contain the following selections.

```json
[{"id":"format","selected":["csv"]},{"id":"extras","selected":["tags"],"other":"Source links"}]
```

Match answers by question ID. A free-text question uses `text`. An Other
answer replaces the selection for single choice and can accompany a multi
selection. After an error or a cut connection, ask again with the same form:
the wait goes on with the same card, also when the person answered in between. The
same form means the same title, `ask`, `why` and questions; anything else is a new
question, and so is the same form once its answer was read. Asked again in a later
turn while it is still open, it keeps its card and its age. Stopping the turn
closes the wait.

The call may take as long as the person does. Over HTTP it answers at once with
an event stream and says every ten seconds that it is still waiting, as
`notifications/progress` if the client sent a progress token. A client that
does not accept `text/event-stream` gets plain JSON at the end. The daemon keeps
up to 128 questions waiting at a time.

Some agents end a tool call after a fixed time, whatever they are sent. Verde
raises that limit in its own server entry where the agent has such a setting,
and says so with the header `X-Verde-Tool-Timeout` (seconds). Without the header
the agent's usual limit counts. Antigravity uses the setting only for the server
from its own file, so in Verde's chats its three minutes stay. Ten seconds before
the limit the call returns with `status: "open"` and a `note`: the question stays
open, the agent goes on without the answer and ends its turn, and the answer
arrives as a new message. After that result, do not ask the same question again.

An answer counts as delivered once the reply with it has reached a client that
was still there. On Windows this is not checked: a reply that was sent counts.
The tool reads the answer with `chat.question.get` and `hold: true`, and then
calls `chat.question.received` or `chat.question.release`. An answer handed back,
or held for two minutes without a word, goes out as a message once the turn is
over, unless you stopped that turn.

Crew forms go first to the owning companion. Call `answer_question` with
the companion's `caller_token`, card `id` and `answers` only within previously
granted authority. For a human decision, pass `escalate: true` in place of
`answers` and supply an `escalation_reason`, a short `title`, plain-language `ask`
and one or two sentences of `why`. With `answers`, a `decision_summary`
tells the person later what was decided. A supervised companion can't answer for a chat with full
access and escalates its questions. Where the user chose "You decide", it picks
one of the offered answers or gives the question back with `escalate: true`.
Only an explicit escalation puts a crew question in Needs you. A timeout or idle
companion keeps it private. Avoid duplicating the form with `record_decision`. A
structured answer never grants a provider tool approval.

Clients check `chat.questions.v1` before calling `chat.question.list`.
Omit `thread_id` for open human questions across chats, or supply it for
thread history including resolved cards. Submit `{id, answers}` through
`chat.question.answer`. Creation and waiting use local daemon calls.

A bare crew blocker stays with the companion. Resolve it privately when
possible. If the person needs to decide, rewrite it with `record_decision`
using `title`, `ask`, `why`, `origin_kind: "crew"`, and the waiting
`workspace_id`, `thread_id` and `turn_id` (also `runtime_id` for a remote
target). Never paste logs or a child report into these fields. Legacy
`question` and `relevance` are accepted as aliases. The person can reply to
the text prompt with ID `answer`. Verde routes it through the existing
decision continuation once. An answer that a supervised chat saves with
`resolve_decision` isn't routed: the result has `continuation_outcome:
"not_sent"` and a `note` with the chat to send it to, and the supervised chat
sends it with `send_chat_message`. View details uses the companion conversation
and `context_message_id`. A request stays open when the crew's turn ends or
another one starts, until it is answered, dismissed or retired. Unlinking the
chat retires it; clearing finished chats keeps a chat with an open request.
If the crew chat can't get the answer, the companion's chat does.

### When a companion may ask

The daemon checks why a companion asks the person, in `ask_user` from its own
chat, `answer_question` with `escalate: true` and `record_decision`. Other chats
are never checked.

| `escalation_reason` | autonomous | steady | careful |
| --- | --- | --- | --- |
| `user_fact`, `explicit_rule` (with `rule_id`), `irreversible`, `external_effect`, `required_approval`, `not_permitted`, `user_asked` | asks | asks | asks |
| `material_tradeoff` | decides | asks | asks |
| `uncertain` | decides | asks with `evidence` | asks |

A refusal is a tool error that says what to do instead: `reason_required`,
`rule_not_found`, `already_decided` (repeat it with `what_changed`),
`delegated_by_preference`, `evidence_required` or `autonomy_decide`. Nothing
reaches the person, and a crew form stays with the companion. A supervised companion
and one that is still being set up may always ask. The daemon checks the form of a
reason, not whether it is true.

A narrow `decision_type` such as `gameplay-defaults` lets the person leave
decisions of that kind to the companion, in one workspace. Broad words and
anything about releases, access, money, accounts, rules or deletion can't be
remembered. A preference never grants an approval. For a choice the companion made without a card, call
`record_decision` with `outcome: "decided"`, a `title` and a `decision_summary`:
it goes to the log only.

Clients check `companion.delegation.v1` before they call
`companion.delegation.list`, `upsert` or `delete`, read
`companion.decision.audit.list`, or send `remember` with `action: "delegate"`.
`remember` repeats `runtime_id`, `workspace_id` and `decision_type` of the
card's own offer. If that has changed, the answer is refused with `scope_changed`
and the card stays open.

For actions advertised by a card, submit `{id, answers: [], action}`.
`snooze` hides the card for two hours. `dismiss` ends a request without
consent. `delegate` asks the companion to decide within its existing
authority. Refresh the list after any action. Provider approvals continue
to use their own protected controls.

## Remote companion children (paired hosts)

Verified companions (with a daemon-minted caller token) can also delegate chats
onto paired remote machines by calling `list_hosts` and passing the optional
`host` selector (`runtime_id`, `profile_id`, or unique label) to covered tools
(`list_workspaces`, `list_chat_threads`, `read_chat_thread`, `open_chat`,
`send_chat_message`, `tail_chat_turn`, `approve_chat_turn`, `stop_chat_turn`,
`list_linked_chats`, `clear_linked_chats`, `list_issues`, `read_issue`,
`list_schedules`). Non-companion callers receive `companion_caller_required`
and see only the local machine in `list_hosts`.

Remote turns are persisted in A's `remote_tasks` / `remote_links` /
`remote_deliveries` tables and tracked by a background watcher (which sleeps
lock-free when no remote tasks are active, and yields priority to foreground
tool calls). Completion, failure, cancellation, blocked reports, and pending approvals
deliver into the companion's parent thread through the same `deliverThreadPrompt`
outbox as local children. Blocker details stay in the companion’s private
queue. Protected approvals retain their host-specific controls. Forwarding `chat.turn.approve`, `chat.turn.cancel`,
`chat.turn.tail`, and `chat.tasks.get` by `turn_id` lets both the user (via a
Needs-you card) and the owning companion answer approvals or stop a remote turn,
the companion with the proof an approval takes if the turn waits for one.
No other agent can.
See [Companion Access to Paired Remote Hosts](companion-remote-hosts.md).

## External MCP clients

Verde's Streamable HTTP endpoint supports the
[2026-07-28 Tasks extension](https://tasks.extensions.modelcontextprotocol.io/specification/2026-07-28/tasks).
On each request declare `io.modelcontextprotocol/tasks` in
`_meta["io.modelcontextprotocol/clientCapabilities"].extensions` and the protocol
version in `_meta["io.modelcontextprotocol/protocolVersion"]`.

1. `tools/call` for `send_chat_message` returns `resultType: "task"` and a durable
   `taskId` (the Verde turn ID).
2. `subscriptions/listen` with `notifications: {taskIds: [...]}` opens an SSE
   response. It acknowledges the selected IDs, immediately sends their current
   state, and sends `notifications/tasks` on changes. Reconnect using the same
   IDs; the initial snapshot includes a result that completed while disconnected.
3. `tasks/get` provides reconciliation. `tasks/update` answers pending approval
   input requests, for chats the caller is
   [proven to have started](#who-may-answer-a-tool-approval-or-stop-the-chat-that-asks). Otherwise it
   returns an error and the request keeps waiting. An answer for a request that no longer waits is an
   error too and has no effect. `tasks/cancel` requests cancellation; while the task waits for an
   approval the same rule applies, and a refusal is an error, not an acknowledgement. These methods require
   `Mcp-Name` to equal `taskId`, plus the normal matching protocol/method headers.

Subscriptions are bounded to 64 task IDs per stream and 32 concurrent streams.
Daemon waits share the existing parking budget; heartbeats are transport-level,
not repeated model tool calls. Results are published after durable transcript
commit. A reported blocker maps to a working task with a status message until
the child yields; the finished tool result then has `isError: true`. Provider
failures likewise use a completed task with an error tool result, as required
by the extension. Approval waits use `input_required` with an elicitation request.

The external host must consume notifications and deliver them into its agent
loop; protocol notifications cannot independently wake an unsupported host.
Legacy clients keep ordinary tool responses and `tail_chat_turn`. Push streams
are implemented on Streamable HTTP; the legacy stdio transport retains reads.

## Verification

`VERDE_IT_SCENARIO=orchestration zig build headless-daemon-it --release=safe -Dbrowser-backend=native_webview`
exercises the real task tool adapter and daemon with an isolated database and
stub providers. It covers parent continuation, approval replies, blocked reports,
cancellation, restart recovery, clearing links, cycle rejection, live SSE delivery,
and reconnect snapshots. No live providers, user daemon, or GUI restart is involved.

## Machines & Usage MCP tools

- `list_machines({ host?, refresh?, caller_token? })`: read-only compact status and hardware metrics (CPU, memory, disk free/total, active agent counts, freshness/offline state) for this machine and authorized paired hosts. Ordinary agents receive local-only results (`restricted: true`); companions with a verified `caller_token` see hosts allowed by their `host_access` policy.
- `get_usage({ view?: "limits"|"tokens"|"cost", range?, provider?, model?, host?, refresh?, caller_token? })`: read-only compact summary of provider plan limits/resets (sorted by least remaining %, capped at 20) or measured token/cost totals (models capped at 10, no time-series), with explicit `coverage` and honesty `notes`. Never exposes secrets or transcript contents, never sums account limits across machines, and keeps reported vs. estimated costs separate. See [Machines & Usage](machines-and-usage.md).
