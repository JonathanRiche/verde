# K-10 chat engine

`chat.zig` runs inside the host transaction, owns only its correlated RPC
results, and uses the existing C/JNI host boundary. It adds no C exports or
platform I/O. `chat_models.zig` defines the native views and
`chat_catalogs.zig` ports the web composer catalogs and Usage cards. All wire
views and query envelopes are in `model_registry.zig`.

Open a thread with `thread_open {workspace_id,thread_id}` (or `focus`). Query
`thread:<suffix>` and `composer:<suffix>`, where the suffix is the percent-encoded
JSON array `[workspace_id,thread_id]`, as specified in core-api.md. Core change
notifications use those same qualified selectors. There are no desktop-mirror
RPCs, host-path uploads, or platform-side transcript reducers.

## Transcript and sends

Backward pages request 40 rows, reduced only by the negotiated page cap, with
opaque cursors. Unsupported first-page methods alone fall back to
`chat.thread.get`. Pages merge by stable message identity without replacing the
streaming overlay. A single independent parked HTTP tail tracks each observed
turn; only applied event sequences advance its cursor. Retried reads preserve
that cursor. Retention gaps refresh committed data before reseeding. Terminal
status triggers a committed transcript read before the overlay is discarded.
The shared `transcript_apply` reducer assembles streamed messages, tools and
diffs. Unknown provider events have a readable system-row fallback.

Sending freezes the draft and settings, creates an optimistic user row,
registers an ephemeral store client if necessary, saves changed settings (or the
first message of a chat) in the chat's own row, uploads image bytes through create/ordered append/commit,
then starts a stable turn/message ID and tails it. Append acknowledgements must
match the transmitted offset. A successful start clears only the submitted
draft revision, which only ever was on this phone: the draft and images the
computer keeps in the row stay. As for the access below, the row is read before
it is written back, again after a conflict, and nothing is sent if it can't be
read. Only a chat the host doesn't have yet is written as the phone knows it.
Ambiguous mutations are visible as uncertain and never replay
automatically. An immediate transcript refresh after start also surfaces the
A-09 gateway's durable access-cap notice while work is running.

Approval state comes from snapshots and tails, including explicit null
resolution by another client. Decisions must identify the current turn and
call. Stop remains pending until tail confirms terminal status. Shell commands
require a confirmation bound to the command and route and both chat:write and
terminal:write. Slash runs use the current daemon catalog. They send the chat and
its shown access, because the host runs a command with the access it has saved for
the chat at most, and as in a supervised chat when a client sends none. Older hosts
ignore what is sent, so an access the host doesn't have yet is saved before the
command goes out. If the host answers `access_denied` to a raise (a phone paired with
Chat), the command runs supervised.

A switch to Supervised is saved at once; any other access goes with the next
message. The core reads the chat's whole row (`core.snapshot`, scope `store`, of its
workspace) and writes it back with only `access_mode` changed (`chat.thread.upsert`,
guarded by the store revision), because the lists leave out the draft and its images
from another device. A closed chat isn't in that answer: it is read with
`chat.thread.get`, which leaves out the draft's images up to v0.1.137, so there they
are lost. Until the
host has it, the choice reads "Supervised (not saved yet)", a follow-up and New conversation wait, and
messages, slash commands and voice requests carry or save it themselves. It is stored
with the thread record and in `chat_index` (`unsaved`), so after a restart it is sent
once connected, without opening the chat. If the host refuses it, the composer shows
the access that counts and says why; a waiting follow-up pauses.

When a connection becomes ready, the core asks what this phone may do
(`device.self.get`, `max_access_mode`). For a phone limited to supervised work (paired
with Chat access) the views leave out what the host refuses it: `catalogs.access` has
only Supervised, Codex' `/shell` is missing, `catalogs.unusable` and
`new_chat.providers` name the agents that never ask before they act, with the reason,
and a chat with such an agent can't be sent to. A new chat starts supervised. Until
the host has answered, everything is offered and the host's refusal decides.

Hosts up to v0.1.137 can write back the full access of a message they had just
accepted. If a turn was running at the save and the lists read in the 30 s after it say
full access, Supervised is saved once more. A list older than the save is ignored.
Mentions and history use query generations so late results cannot replace a newer search.

## Persistence and follow-ups

Thread records live at `vc/1/<host_id>/chat/<sha256(JSON identity)>` and contain
versioned draft/selection data plus the optional frozen follow-up receipt and
route. They are loaded lazily when that thread is opened; no storage-listing
API is required. All writes use the acknowledged secure-store effects; one
write per thread is in flight and later edits coalesce behind it. An attachment
is copied from the platform's `AttachmentInput`, never read from a URI. The
initial local event budget still limits total supplied bytes; a record is
bounded to 512 KiB and exhaustion returns resource_limit without committing.

On hosts advertising `chat.mid_task_reply.v1`, `followup_submit` with
`kind: "ask"` sends a plain text question directly to `chat.turn.mid_task_reply`.
It clears the matching draft revision only on acceptance. The two complete
message events arrive through the existing turn tail. This request never
consumes a local queue slot or retries as a new turn.

There is no daemon queue/pull-back RPC. Queue/steer receipts are durable before
clearing the draft; a second durable `sending` receipt gates network dispatch.
Host receipts that chat will still update (queued follow-up, send, unacked
storage write, open request) count as in flight and survive rolling eviction,
so a settled-looking follow-up keeps its dedupe until it is dispatched.
Remote image follow-ups queue. Restored work is paused and restored `sending`
is uncertain. Retry of uncertain delivery reads tail evidence instead of
reinvoking a steer. Pull-back/cancel applies only to unsent work. Only the web's
four exact pre-acceptance invalid_state rejections permit steer fallback; RPC
converts that allowlist to a boolean and does not expose daemon error prose.
Successful parent completion can dispatch an active local queue in foreground;
failed/aborted parents leave it paused. Background/reconnect never unpauses it.
Only a real transport invalidation pauses it: a background held within its
grace (core-api.md `background`) keeps the transport and leaves it alone.
A page or tail read cut off by our own transport invalidation (domain
`transport`, code `cancelled`) is not a thread error: the transcript stays,
the tail resumes at its cursor once online, and a cancelled first page fails
only its focus receipt, which the platform re-sends on the next ready edge.

## Models and interpretation of revision 1

Composer choices retain provider IDs, effort/variant rules, access choices,
fast-mode support and dynamic catalog overrides. The usage view carries the
web's structured provider limits/statistics/recent values rather than guessing
numeric token counts from formatted prose. Only system messages authored
`Usage` are parsed. History uses the same rolling 24-hour/seven-day buckets as
K-09, with injected wall time.

The engine opens threads known to K-09's snapshot/catalog and rejects foreign
runtime/profile bindings. Workspace/thread creation and cross-host routing
remain their owning UI/runtime tasks. Thread records are restored on opening
that thread, and no background/offline queue dispatch is performed.

## Fixtures and verification

`src/fixtures/chat/record.py /absolute/path/to/verde-daemon` owns a temporary
state/config directory, private Unix socket, finite request/startup deadlines,
and deterministic teardown. It enables only the daemon's built-in hermetic
stub. It records two pages, start, tail events and committed messages; there is
no live provider, user daemon or network. The access-cap fixture is seeded
through real `chat.message.append` using A-09's exact text; it is explicitly
not represented as a gateway recording. Provenance includes the binary hash.
Ordinary tests replay the committed recordings without launching a daemon.

The host harness additionally covers stale approvals, read retries, chunk
offsets, newer draft preservation, storage acknowledgements/failures, restored
and uncertain follow-ups, explicit fallback, shell confirmation and scope
rejection. K-14 owns the real gateway/daemon end-to-end contract suite.
