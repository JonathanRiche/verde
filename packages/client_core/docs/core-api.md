# Mobile client core API, revision 1

Status: K-03 specification for orchestrator review before K-06. This is a
proposed local ABI and JSON contract, not a claim that the exports exist yet.
Only `vc_version` exists in the current [header](../include/verde_client.h).
K-06 implements the boundary; K-07–K-12 implement the features below. The
[plan §5](../../../docs/mobile-app-plan.md#5-the-zig-client-core-packagesclient_core)
and [task definitions](../../../docs/mobile-app-tasks.md) define scope.

## 1. Ownership and ABI

One host handle represents one saved host profile, including its auth,
connection, sync, chat and terminal-pump state. The platform owns the host
list, active-host selection and one handle per loaded profile. `hosts` returns
one host row; the platform concatenates these rows, never merges runtime data.
A local `host_id` survives re-pairing and is distinct from the remote
`runtime_id`. Thread identity is `(host_id, workspace_id, local_thread_id)`;
a provider thread ID is not a local thread ID.

The core performs no sockets, filesystem access, thread creation, clock reads,
OS entropy reads or platform callbacks. It returns effects. The platform runs
those effects and serializes their completions back onto the owning executor.
Android uses a single-thread coroutine dispatcher per host; Swift uses an
actor per host. Calls on one handle must never overlap or re-enter. Separate
hosts and independent terminal handles may run concurrently. No global
current-host state is permitted.

The following declarations are **new API to implement**, including the local
C types; they are not existing headless wire types:

```c
typedef struct vc_host vc_host;
typedef struct vc_term vc_term;
typedef struct { unsigned char *ptr; size_t len; } vc_buf;
/* 0 = success, 1 = invalid argument/JSON, 2 = unsupported API revision,
   3 = allocation failure, 4 = invalid lifecycle, 5 = resource limit. */
typedef int32_t vc_status;

vc_status vc_host_new(const unsigned char *json, size_t len, vc_host **out);
void vc_host_free(vc_host *host);
vc_status vc_host_handle(vc_host *host, const unsigned char *json,
                         size_t len, vc_buf *out);
vc_status vc_host_query(vc_host *host, const unsigned char *selector,
                        size_t len, vc_buf *out);
void vc_buf_free(vc_buf buf);
const char *vc_version(void);
```

Use C `size_t`/`int32_t` from the standard headers. Inputs are borrowed only
for the duration of a call; any retained strings/bytes are copied. Null input
is legal only with zero length. Strings are UTF-8, length-delimited, not
NUL-terminated. Outputs use `std.heap.c_allocator` and remain valid across
subsequent calls and even handle destruction. Free each exactly once with
`vc_buf_free`; `{NULL,0}` is a no-op. Never free the static `vc_version` string.
Constructors clear `*out` on failure; buffer-returning functions clear `*out`
before work. No Zig error, panic, exception or arena pointer crosses the ABI.
Invalid pointers and use-after-free remain caller bugs.

A call arena holds decoding and temporary work; retained state and output
buffers have separate ownership. An allocation/encoding failure must not
silently commit an event while losing its effects: stage and commit state and
the complete output together. Malformed events leave state unchanged.
JNI mirrors these operations, copying JVM byte arrays; it must not retain a
pinned JVM pointer. Native handles are opaque tokens to Kotlin. C buffers are
copied and freed by the wrapper before returning to Kotlin. K-06 maintains
the header, exports and JNI wrappers together.

Constructor JSON:

```json
{"api_version":1,"host_id":"phone-profile-1","label":"Dev host",
 "https_url":"https://host.example","wss_url":"wss://host.example/ws",
 "client_revision":1,"session_nonce":"platform-generated-128-bit-hex",
 "jitter_seed":12345}
```

The platform generates fresh cryptographic `session_nonce` and a jitter seed
for each handle; the core derives local operation IDs from nonce + counters.
This is not device authentication material. Pair exchange nonces are supplied
separately by the pairing intent and retained across retries. URL validation
uses the shared profile rules and requires HTTPS/WSS for mobile; reject URL
userinfo, fragments and credential query parameters. Discovery cannot silently
change a trusted origin. URLs may be null for an unpaired profile; the `pair` intent supplies and
validates them before any transport effect. A new handle starts inert;
construction emits no I/O.

## 2. JSON framing, IDs and time

Every event has `{api_version:1,type,now_ms,wall_time_ms,...payload}`.
`now_ms` is platform monotonic milliseconds, nondecreasing for the handle;
`wall_time_ms` is Unix milliseconds, used for token expiry/history. The core
never obtains time itself. Re-evaluate expiries on foreground/network events;
wall-clock changes do not move monotonic timers. Injected seed and time make
harness runs deterministic.

`vc_host_handle` returns `{api_version:1,revision,effects:[...]}`. Each effect
has `{type,effect_id,generation,...payload}`. IDs are opaque strings unique
within the handle, including across reconnects. `generation` is a decimal
string counter incremented when transport/sync work is invalidated. Platform
completion events echo the effect's ID and generation. A WS connection uses
its opening `effect_id` as `socket_id` on all subsequent events. Timers have
unique `timer_id`s; replacing a timer allocates a new ID. Unknown, duplicate,
cancelled or old-generation completions are ignored and return an empty batch.
Storage operations are tracked separately: reconnecting must not discard a
pending credential write; only shutdown/removal invalidates those completions.

A user intent has `intent_id`, retained in its operation result. Repeated IDs
with identical payload return the existing outcome, never send twice; reuse
with a different payload is rejected. Receipts are bounded by a rolling limit,
never by lifetime volume: in-flight receipts (`pending`, `uncertain`, or still
referenced by an engine) are never evicted, so their IDs cannot be replayed into
a second mutation; settled receipts stay deduplicated for a recent window and
then evict oldest first. If in-flight receipts alone reach the cap, a new
intent succeeds at the ABI with a failed `Operation` carrying the retryable
`resource`/`backpressure` error; it ran nothing, so its ID may be retried.
Persistence receipts extend this protection across process death where noted.
Daemon RPC IDs are numeric `u64` as required by `protocol.Request`, independent
of local correlation IDs. Match response IDs as well as the owning HTTP effect.

The adapter must execute every effect from a successfully returned batch or
report its typed failure; dropping a batch is a host-fatal integration error.
It must not replay a batch after partial execution.

All local JSON counters, revisions, offsets and sequences that may exceed
2^53 are decimal strings. Pixel/grid sizes and bounded millisecond delays are
JSON integers; timestamps fit signed 64-bit milliseconds. Daemon JSON remains
unchanged: convert losslessly in the core, never via a floating-point parser.
Nullable fields use explicit `null`; arrays are always arrays. Ignore unknown
object fields for forward compatibility, reject unknown input event tags and
unsupported `api_version`. Unsupported feature intents return an operation
error rather than being silently accepted by the K-06 skeleton.

Effects in a batch are ordered for dispatch, not completion. Issue independent
HTTP requests concurrently; a parked tail must not block an interactive send
or approval. Dependencies are expressed by waiting for completion before
emitting the dependent effect. The platform may complete synchronously but
must enqueue that event after the current call returns. Queries are pure and
never drain effects, start requests or advance timers.

## 3. Lifecycle and platform events

The connection phase follows existing `connection.Phase`: `disabled`,
`connecting`, `handshaking`, `awaiting_trust`, `ready`, `failed`, `reconnecting`.
The local host model adds `lifecycle` (`created`, `foreground`, `background`,
`stopped`), `auth_state` (`loading`, `unpaired`, `paired`, `repair_required`, `signing_out`, `signed_out`)
and `sync_state` (`empty`, `loading`, `ready`, `stale`). These are orthogonal.

| Event | Payload and behavior |
| --- | --- |
| `start` | `foreground:bool, network_available:bool`; once per handle, read stored profile/credentials and local receipts. No authenticated I/O until reads and trust checks succeed. |
| `foreground` | Resume auth, handshake/snapshot and active tails; repeated events are harmless. Within a background grace hold (below) the connection simply continues; a resumed socket must then show a fresh frame within 10 s or it reconnects. |
| `background` | `grace_ms?:int|null`. A ready, paired connection is held for `grace_ms` (default and maximum 30 000): the WS, in-flight HTTP and timers stay up, but nothing new connects, refreshes a token or re-tickets, and the host reports `lifecycle: background`. The hold ends with the full background transition (close WS, cancel polling/reconnect timers and HTTP work, drop the token, mark views stale) when its timer fires, the auth socket closes, transport is invalidated (network change, sign-out removal, shutdown), or on `background` with `grace_ms: 0`. A `foreground` after more than the grace by either clock (wall time counts through device sleep) also ends it, then reconnects. Without a ready connection, or with `grace_ms: 0`, the transition is immediate. Finish already-issued storage writes. No automatic queued send while backgrounded. |
| `network_changed` | `available:bool, network_id:string`; invalidate transport attempts on a changed network, reconnect with jittered backoff only while foregrounded and available. A paired host is tried at once, then about 0.5, 1, 2 and 4 s after each failed try, then at most 8 s after it, and from three minutes into the outage 30 s after it. A changed network, `foreground` and `retry_connection` start again from the beginning. |
| `client_info` | `platform:android|ios, app_version, build, os_version?, device_model?, locale?, notification_permission?:granted|denied|not_determined|provisional, app_lock_enabled?, background_restricted?, battery_optimized?, companion_bubble?`. Send at start and on every foreground. The core drops characters and lengths the host would refuse and calls `device.client_info.report` (`device.client_info.v1`, needs `device:read`) when a connection becomes ready or the app returns to the foreground; older hosts get nothing. No result or view; failures are silent. Never include ids, tokens, URLs or content. |
| `http_response` | `effect_id,generation,status:int|null,headers:[{name,value}],body_base64:string|null,error:TransportFailure|null`; exactly one HTTP response or transport failure. Body contains original bytes, even for non-2xx responses. |
| `ws_open` | `socket_id,generation,protocol:string`; handshake completed, never means core sync is ready. |
| `ws_message` | `socket_id,generation,text:string`; one complete text message, fragments assembled by platform. Binary/oversized frames close with a protocol failure. |
| `ws_closed` | `socket_id,generation,code:int|null,clean:bool,error:TransportFailure|null`; also reports failed opens. Do not pass an arbitrary peer reason into logs. |
| `timer_fired` | `timer_id,generation`; one-shot, at or after its deadline. Ignore cancelled IDs; if delivered early re-arm for the remaining delay. |
| `secure_store_value` | `effect_id,generation,key,value_base64:string|null,error:PlatformFailure|null`; null without error means missing, not storage failure. |
| `secure_store_done` | `effect_id,generation,key,error:PlatformFailure|null`; acknowledgement for put/delete, required before dependent auth/send effects. |
| `tls_peer` | `effect_id,generation,origin,spki_sha256,system_trusted:bool,error?:TransportFailure|null`; failed probes report an empty SPKI, `system_trusted:false`, and a typed error (network/timeouts retry; TLS rejection does not). Omitted error preserves the original trust-result behavior. Preflight result for the same origin, before sending sensitive bytes (see below). |
| `terminal_applied` | `effect_id,generation,terminal_id,grid_revision,error:PlatformFailure|null`; acknowledgement that a PTY output batch reached its VT handle. |
| `terminal_reply` | `terminal_id,bytes_base64`; raw VT-generated device reply, as described in §10. |
| `push_received` | `workspace_id,thread_id,turn_id,kind`; a push the platform opened while this handle is loaded (K-17). Updates attention without another `notify`; see [push.md](push.md). |
| `download_response`, `download_progress`, `download_done` | One download attempt's answer, bytes and end; see §13. |
| `shutdown` | Stop all networking/timers, invalidate callbacks and emit needed cancellations; does not revoke or erase pairing. No later event except duplicate shutdown is accepted. |

`TransportFailure` is a new local shape `{kind,code}`: `kind` is `network`,
`timeout`, `cancelled`, `tls`, `server_unavailable` or `resource`; `code` is a
small allowlisted platform diagnostic, never exception text. `PlatformFailure`
is `{code}` with `unavailable`, `locked`, `denied`, `io` or `resource`.

Before `vc_host_free`, run shutdown's cancellations, detach the platform's
callback routing and ensure no call is in flight. Free itself performs no
I/O and cannot return cleanup effects. Host free never frees independently
created terminal handles. App termination may prevent shutdown; persisted
state must recover without assuming callbacks were delivered.

## 4. Effects

| Effect | Payload and executor contract |
| --- | --- |
| `http_request` | `method,url,headers:[{name,value}],body_base64:string|null,timeout_ms,max_response_bytes,tls:{origin,spki_sha256}`. Report one `http_response`; no automatic application-level retry, redirects or cookie/Origin injection. Enforce the response byte cap while streaming. |
| `http_cancel` | `request_id`; cancel locally, never interpreted as undoing a daemon mutation. Late responses are harmless. |
| `ws_open` | `url,protocols:[string],tls:{origin,spki_sha256},max_message_bytes`; protocols include `verde.v1` and a single-use `verde.ticket.<ticket>`, never a ticket in the URL. |
| `ws_send` | `socket_id,text`; ordered on that socket. Send failures report `ws_closed`; no interactive/parked RPCs here. Used only for K-16's `core.changes.mode` opt-in (see `sync.md`). |
| `ws_close` | `socket_id,code`; idempotent local close. |
| `set_timer` | `timer_id,delay_ms,purpose`; one-shot monotonic timer. `purpose` is a non-sensitive enum for tests/diagnostics. |
| `cancel_timer` | `timer_id`; idempotent cancellation. |
| `secure_store_get` | `key`; return `secure_store_value`. |
| `secure_store_put` | `key,value_base64`; atomic durable replacement; return `secure_store_done`. |
| `secure_store_delete` | `key`; absent already is success; return `secure_store_done`. |
| `state_changed` | `revision,scopes:[query-selector]`; coalesced once per batch, after state commit; platform re-queries affected selectors. `hosts` and `operations` appear only when their own data changed (see §6). |
| `notify` | `notification_id,kind,title,body,target:{host_id,workspace_id,thread_id},actions:[string]`; sensitive UI content, not a log. Platform chooses native presentation; focused-pane suppression is owned by the core (K-17). |
| `log` | `level,code,fields`; fixed event codes and allowlisted counts/statuses only. No bodies, paths, URLs, headers, pair links, tokens, credentials, clipboard or provider error text. |
| `tls_probe` | `origin`; platform performs system trust validation and obtains SPKI without transmitting pair/device secrets, reports `tls_peer`. |
| `download_fetch`, `download_write`, `download_stop`, `download_delete` | Resumable downloads into a private file; see §13. |
| `terminal_output` | `terminal_id,reset:bool,bytes_base64,next_offset`; adapter resets/recreates VT when requested, writes bytes once, then reports `terminal_applied`. |

`tls_probe`, `terminal_output`, `http_cancel`, `secure_store_done`, `tls_peer`,
`terminal_applied` and `shutdown` are deliberate additions to the plan's sketch:
they close the TLS, cancellation, persistence and separate-VT ownership loops.

TLS uses normal platform certificate/hostname validation **and** the accepted
SPKI SHA-256 pin. A probe is not authorization to send secrets: every actual
HTTP/WS connection must enforce the pin before request bytes leave the device,
including when connection pooling is used. A changed key requires explicit
re-trust. Never accept an invalid system certificate just because its key is
pinned. Trust UI reads a proposal from `hosts`; `trust_decision` names its ID.
Persist the accepted proposal before pairing/auth. Existing `pin_controller`
models durable runtime identity adoption; its current file performs I/O and
does not implement SPKI validation. K-04/K-07 reuse the pure decision rules,
not its filesystem implementation or an imaginary existing TLS API.

Storage keys are scoped as `vc/1/<host_id>/<record>`, where host IDs are locally
generated safe components. Records are `profile`, `credential`, K-16's `sync`
resume checkpoint, and encoded thread-specific `draft`/`followup` receipts. Never concatenate unescaped daemon
IDs into paths. Platforms may implement content receipts in encrypted app-local
storage behind this interface; credentials use Keystore/Keychain and no cloud
backup. Access tokens and WS tickets remain in memory only. Missing credentials
mean unpaired; locked storage means retry/unlock, not unpaired. Write failures
remain visible in host/composer errors and must not lose drafts. Queries and
logs never expose stored credentials or tokens.

## 5. User intents

Each row is an event `type`, with common event fields and `intent_id`.
Optional values below may be null. These are new local names, not RPC names.

| Intent | Payload / result |
| --- | --- |
| `sign_out` | `host_id`; revoke this handle’s authenticated device, then delete credential, pin, the K-16 sync checkpoint and the K-17 attention, push-key, chat-draft/follow-up and chat-index records. `auth_state:signed_out` only after every delete acknowledgement. Offline/ambiguous outcomes report operation error `sign_out_unconfirmed` without wiping. |
| `forget_host` | `host_id`; explicitly delete the same local records as `sign_out` without revocation. The UI must warn that the device may remain listed on the desktop. |
| `pair` | `link,device_label,client_nonce`; parse supported custom/App Link form, code only from fragment. Keep nonce stable across a lost exchange response. Manual entry is normalized by the platform to the same link. |
| `trust_decision` | `proposal_id,accept:bool`; reject stale proposals. Denial leaves host disabled without auth traffic. |
| `retry_connection` | Retry a recoverable connection; cannot override identity/TLS rejection. |
| `focus` | `workspace_id,thread_id,terminal_id` nullable; controls active reads, PTY pump and foreground attention suppression. Focus (and `chat_watch`) survives backgrounding: after a reconnect or a return from the background hold the core re-reads the newest page of a focused or watched chat that is not mid-turn (a running turn resumes by tail), so a reply committed while away shows without a new `focus`. |
| `thread_open` / `thread_load_older` | `workspace_id,thread_id`; load first/next transcript page, one outstanding older-page request per thread. |
| `chat_watch` | `workspace_id,thread_id,on`; `on:true` keeps this one thread tailing (every active turn, including daemon-started ones) alongside the focused thread, paging it in first if needed. Watching another thread replaces it. It survives focus changes and backgrounding (tails resume at their cursor), and is cleared by `on:false` (always succeeds) or sign-out. |
| `chat_react` | `workspace_id,thread_id,message_id,emoji,on`; `chat.message.react`. The row's `reactions` update at once and roll back if the call fails (the receipt fails, with no thread error). `emoji` is 👍 ❤️ 😂 🎉 👀 ✅ 🙏 🔥 or one single emoji, else `invalid_reaction`. Needs `chat:write`. |
| `history_search` / `history_load_more` | `query,workspace_id` / no extra fields; results live in `workspaces.history`, new query invalidates previous cursor. |
| `draft_set` | `workspace_id,thread_id,text,attachments:[AttachmentInput]`; replace and persist local draft. |
| `composer_select` | `workspace_id,thread_id,provider,model,effort,access,speed`; whatever changes is validated against the available catalogs (`invalid_selection`). Values the chat already has are kept even when the host no longer lists them, and Claude's old `default` model reads as `opus`. In the composer view `selection.effort` `""` is a picked Default (only where the model offers it) and null means nobody picked one; the host gets both as unset. |
| `composer_reply` | `workspace_id,thread_id,message_id,quote,author`; sets the thread's pending reply to a passage of `message_id` (in this thread), saved with the draft like its text and shown as `composer.reply`. The quote is trimmed (empty: `invalid_reply`) and over 2000 bytes cut on a UTF-8 boundary ending in "…"; the author is cut to 128 bytes. An empty `message_id` clears it. `send` and `followup_submit` carry it as `reply_to:{workspace_id,thread_id,message_id,quote,author}` on `chat.turn.start`/`chat.turn.steer` and on the optimistic row, and clear it when accepted like the text (a failed send keeps it). Show Reply only when `composer.can_reply` (host capability `chat.reply_to.v1`). |
| `send` | `workspace_id,thread_id,draft_revision,voice?:bool` (default false); snapshot draft/settings into a stable operation, reject stale revision or unsupported scope. `voice:true` marks a spoken message: its `chat.turn.start` carries `orchestration_note` with the fixed `<voice_turn>…</voice_turn>` text (`chat.VOICE_NOTE`), which the daemon appends to the provider prompt but never shows in the transcript. |
| `turn_cancel` | `workspace_id,thread_id,turn_id`; cancellation is pending until daemon state confirms. |
| `followup_submit` | `workspace_id,thread_id,draft_revision,kind:queue|steer|interrupt|ask,voice?:bool`. Use `ask` only when `composer.can_ask` (running turn, host capability `chat.mid_task_reply.v1`, plain text without attachments or a quote). It calls `chat.turn.mid_task_reply` directly, clears the matching draft on acceptance, and leaves queued work unchanged. Other kinds use a durable receipt before dispatch. `voice` is persisted on the follow-up (`Followup.voice`) and adds the voice note when it starts a new turn (`queue`, or a steer that falls back to the next turn); `chat.turn.steer` has no note parameter, so an inline steer is sent without it. `interrupt` immediately sends `chat.turn.cancel {turn_id,followup_pending:true}` (a stop with a pending follow-up is not a user stop) and, as soon as the turn is terminal (any status), dispatches the follow-up exactly like `queue` after completion (same next turn ID, persisted record, attachments and voice flag). If the cancel fails outright the follow-up becomes `queue`. Images force `steer` to `queue` but may `interrupt`. |
| `followup_retry` / `followup_pull_back` / `followup_cancel` | `workspace_id,thread_id,followup_id`; enforce delivery state, not just UI button state. |
| `question_list` | Optional `thread_id` filters to one thread including resolved cards. Omit it to fetch all open human questions and companion decisions. Cards may include `ask`, `why`, `companion_id`, `companion_name`, `companion_thread_id`, `context_message_id` and `actions`. A host with `companion.delegation.v1` adds `created_at_ms`, `updated_at_ms`, `origin` (`companion|crew|chat`), `source {workspace_id,workspace_label,thread_id,title,runtime_id?}` (absent for a private chat), `decision_type`, `escalation_reason`, `quiet`, `decided_by` (`user|companion`) and `remember {companion_id,runtime_id,workspace_id,workspace_label,decision_type,label,preview}`. The core passes cards through as they are. Open companion context for details. Requires `chat.questions.v1` and `chat:read`. After success query `questions:<intent_id>` for `data.items`. |
| `question_answer` | Send the card `id` and `answers:[{id,selected:[string],other?,text?}]`. For an advertised action send `answers:[]` and `action` set to `snooze`, `dismiss` or `delegate`. With `delegate`, `remember:{runtime_id,workspace_id,decision_type}` also makes it a standing preference: copy the three fields from the card's own `remember` offer, and only when the user ticked the box (no offer, no box). Null or absent sends nothing. `remember` with another action fails `invalid_params`; on a host without `companion.delegation.v1` it fails `unsupported` and nothing is answered. `scope_changed` means the offer changed: nothing was answered or remembered and the card stays open, so refresh the list and ask again. Requires `chat.questions.v1` and `chat:write`. After success query `questions:<intent_id>` for the card in `data`. Remove `resolved`, `snoozed`, `dismissed` and `delegated` cards from open lists. Both question intents share a memory-only cache of the eight most recent successful responses. Refresh the list if a reply has expired. |
| `approval_decide` | `workspace_id,thread_id,turn_id,call_id,decision:approve|deny`; explicit current approval only. In a chat that isn't open (a companion's card) the core can't tell and lets the daemon decide. A request that is gone or was replaced fails with `stale_approval`, or `rpc_code` `not_found` from the daemon: tell the person that the answer had no effect. |
| `approval_text` | `workspace_id,thread_id,turn_id,call_id`; gets the real text of the open chat's approval, for Copy when `request.exact` is false. After success it is in `approval.real`. |
| `shell_prepare` / `shell_confirm` | `workspace_id,thread_id,command` / `confirmation_id,accept`; confirmation is bound to exact command, cwd, host and thread. |
| `slash_search` / `slash_run` | `workspace_id,thread_id,query` / `workspace_id,thread_id,command,args`; use daemon catalogs. A command runs with the access the chat shows; a raised one is saved on the host first. |
| `mention_search` | `workspace_id,thread_id,query`; latest query wins; no local file reads. |
| `terminal_create` | `workspace_id,cwd,cols,rows`; daemon session only (paired mobile uses `session.*`). |
| `terminal_attach` / `terminal_detach` | `terminal_id`; subscribe/unsubscribe local pumping, does not kill the remote session. |
| `terminal_input` | `terminal_id,vt_modes:{application_cursor,bracketed_paste},input:{kind:text|key|paste,text?,key?,ctrl,alt,shift}`; core encodes keys and ordered paste chunks. |
| `terminal_resize` | `terminal_id,cols,rows`; positive bounded grid, coalesce pending resize. |
| `terminal_kill` | `terminal_id`; explicit session kill. |
| `push_register` | `platform:android|ios,send_token,key_seed_base64`; keep this host's push key and call `device.push.register` (K-17, [push.md](push.md)). Needs `device:write`. |
| `signin_refresh` | No extra fields; read the browsers that ask to be let in again. Settles at once; the `signin` view says how the read went. |
| `signin_decide` | `request_id,match_code,allow:bool,remember:bool,preset:full|chat|monitor`; `access.signin.decide`. **Send it only for a person's tap**, never for a link, a notification or a remembered choice, with the code that was on screen (the host compares it). It succeeds with `signin.answer.outcome` `allowed`, `denied` or `gone` (already answered or expired: a plain message, not an error). Failure codes, each with a message to show: `offline`, `busy`, `sign_in_code_mismatch`, `access_denied`, `rejected`, and `unconfirmed` (sent, but no answer came back). Needs `device:write`. |
| `signin_revoke` | `device_id`; `access.signin.revoke`: signs one browser out. One already gone succeeds. Fails like `signin_decide`. |
| `new_chat_select` | `workspace_id,provider?,model?,effort?,access?,speed?`; the New chat sheet's working selection, validated like `composer_select`. A missing provider keeps the current one, then uses the host's `config.chat.new_chat_provider`, then the workspace's provider (else `codex`). Opening the sheet (no provider) or switching provider with no model, effort or speed pre-fills them from `config.chat.new_chat_defaults`. The model is named before the live model list arrives, and falls back to the provider default if that list lacks it; an explicit pick, including Default, is kept. A new workspace or provider loads `provider.models.list` into `manage.new_chat.catalogs` (D-10). |
| `thread_create` | `workspace_id,provider,model?,effort?,access?,speed?`; validated against the same catalogs. Registers a client if needed, then calls `chat.thread.upsert` with a new `web-thread-*` ID, the title `New Chat`, `committed:false`, `profile_id:local`, `repository_id:primary`, and `access` defaulting to `full_access`. The job's `thread_id` is set immediately. On success the thread opens right away (`thread_open`), even before sync lists it. The first `send` commits it. A closed workspace fails locally with `workspace_archived`. Needs `chat:write`. `workspace_id:"@no-workspace"` (both intents) means No workspace: the host's general workspace, a managed `workspace.create` (empty path, label `No workspace`) under the fixed request key `verde:no-workspace` (then `:1`…`:7` after a `conflict`, left by a removed one), so its id is that key's hash on every client. `thread_create` creates it on first use (or reopens it), which also needs `repository:write`, and the job's `workspace_id` is the real id. `workspaces.items[].no_workspace` marks it. |
| `workspace_create` | `path,label?`; an absolute path without `.`/`..` segments, whitespace and trailing `/` trimmed. The ID matches the web's fallback (wyhash seed 0, lowercase hex), and the label defaults to the last path component. Calls `workspace.upsert` with `{workspace_id,label,path}`. A known open folder with no label succeeds without an RPC; a known closed folder is reopened like `workspace_archive`. Needs `repository:write`. |
| `workspace_rename` / `workspace_archive` | `workspace_id,label` / `workspace_id,archived:bool` (false reopens). Reads `core.snapshot {workspace_id,scopes:[workspaces]}`, then sends `workspace.upsert` with the full metadata (minus threads/messages) at `expected_store_revision`. On `conflict` it re-reads, up to three attempts. Needs `repository:write`. |
| `workspace_identity` | `workspace_id,icon_index:0..15?,color_index:0..7?`; null or absent means automatic (id hash). Out-of-range values fail locally with `invalid_identity`. Same snapshot → `workspace.upsert` path and conflict retry as rename; both keys are always written, a reset as explicit `null`. Needs `repository:write`. |
| `workspace_close` | `workspace_id`; `workspace.close`, which stops the workspace's sessions and archives it. A busy workspace fails with code `workspace_busy` and `busy:{pending_turns,running_tasks}` on its job; the UI asks the user to stop them first. Needs `repository:write`. |
| `directory_list` | `path?`; `workspace.directory.list`, latest wins. A null path starts at the parent of the first known workspace (the daemon accepts workspace parents and home as roots). Needs `repository:read` and the runtime capability `workspace.directory.v1` (else `unsupported`). |
| `companion_refresh` | No extra fields; `companion.list` into the `companion` view, coalesced with a read in flight. Needs `chat:read`; a host without the method sets `supported:false`. The `companions` change topic (legacy and delta feeds) re-reads a loaded list automatically (live sync). |
| `companion_create` | `name,provider,model,look?,shape?,color?,autonomy?,orders?,effort?,speed?` (`provider`/`model` required and non-empty, else `invalid_params`); `companion.create` with only the given fields (scope is always `all`). Checked locally: name 1–32 bytes after trimming, no control characters, unique case-insensitively (`invalid_name`, `duplicate_name`); at most 8 (`too_many_companions`); `look`/`shape`/`autonomy` from the catalog (`invalid_look`, `invalid_shape`, `invalid_autonomy`); `color` `auto`, `original` or `#rrggbb` (sent lowercase; `invalid_color`); orders ≤ 1024 bytes. Success shows the companion at once and sets `last_created`. `speed` is `off`/`on` as in `composer_select`, or `""` for the harness default, in every companion intent and view; the core sends the daemon its `standard`/`fast`. Up to 8 writes in flight (`busy`). Needs `chat:write`. |
| `companion_update` | `id,revision?,name?,look?,shape?,color?,scope?,scope_workspace_ids?,autonomy?,provider?,model?,orders?,sort_index?,lead?,routines_freely?,effort?,speed?` (`effort`/`speed`: `""` = harness default; otherwise checked like `composer_select` when the provider's model list is loaded, else by shape; `invalid_params`); `companion.update` with only the given fields (`provider`/`model` may change but not be blank: `invalid_params`), same local checks plus `scope` `all`/`selected` (`invalid_scope`). `revision` makes it conditional; a stale one fails `stale_revision` and re-reads the list. Needs `chat:write`. |
| `companion_delete` | `id`; `companion.delete`. Deleting a companion that is already gone (`not_found`) succeeds. Needs `chat:write`. |
| `companion_new_conversation` | `id`; `companion.new_conversation`: a fresh thread for the companion (the previous one is archived and stays readable); the answer's companion replaces the row. `companion_busy` while a turn runs. Waits (`pending`) until a switch of the old thread to Supervised is saved, and fails with that error if it was refused. Needs `chat:write`. |
| `companion_set_active` | `id`; `companion.set_active`, then `active_id` from the answer. Needs `chat:write`. |
| `companion_activity_refresh` | `id,limit?(1..500, default 50),before_ms?`; `companion.activity.list` into `companion_activity` (a `before_ms` page is appended; `has_more` when a page was full). Needs `chat:read`. |
| `companion_memory_refresh` | `id`; `companion.memory.read` into `companion_memory`. Needs `chat:read`. |
| `companion_needs_you_refresh` | `id?` (absent = all companions). Reads `companion.needs_you.list` into `companion_needs_you`. The core excludes private blockers and, with `chat.questions.v1`, decisions already served by `question_list`. `counts` is null on an older host. Needs `chat:read`. |
| `companion_delegations` | `companion_id?` (absent = all companions); `companion.delegation.list` into `companion_delegations`, coalesced with a read of the same filter in flight. This and the next three fail `unsupported` without `companion.delegation.v1` and send nothing. Needs `chat:read`. |
| `companion_delegation_upsert` | `companion_id,id?,runtime_id?,workspace_id,decision_type,label?,enabled?,revision?`; `companion.delegation.upsert`. Without `id` it adds one; with `id` it changes that one, so send its `runtime_id`, `workspace_id` and `decision_type` along. An empty `runtime_id` is this host. Shown at once with `pending`, and undone when the host refuses. Without `revision` the core sends the one on screen, so a change made elsewhere meanwhile gives `conflict` (as does a second preference for the same scope) and the list is read again. Checked locally: `scope_required` (no workspace), `invalid_decision_type` (3–48 bytes of `[a-z0-9]+(-[a-z0-9]+)*`; the host also refuses broad and protected types), label ≤ 80 bytes on one line (`invalid_params`), `busy` while that preference is being saved. A phone limited to supervised work gets `insufficient_scope`. Needs `chat:write`. |
| `companion_delegation_delete` | `companion_id,id`; `companion.delegation.delete`. One already gone succeeds. Allowed on a limited phone, as it only takes authority away. Needs `chat:write`. |
| `companion_decision_audit` | `companion_id?,limit?(1..100, default 50),before_ms?,before_id?`; `companion.decision.audit.list` into `companion_decision_audit`. For the next page send the last item's `created_at_ms` and `id`; anything else as `before_*` fails `invalid_params`, since it would leave a gap. Needs `chat:read`. |
| `companion_crew_index_refresh` | No extra fields; `companion.crew.list` into `companion_crew_index`. Needs `chat:read`. |
| `companion_memory_write` | `id,file(soul|user|memory|topics/<[a-z0-9_-]{1,64}>),body(≤ 64 KB),expected_fingerprint?`; `companion.memory.write`, then re-reads a loaded memory panel. Pass the fingerprint the edit started from (`companion_memory.fingerprints`, or the topic's own; empty on older hosts, then omit it): `memory_conflict` means the file changed since and nothing was written. Needs `chat:write`. |
| `companion_memory_undo` | `id,memory_id`; `companion.memory.undo`. Needs `chat:write`. |
| `companion_skills_refresh` | `id`; `companion.skill.list` into `companion_skills`. Without `companion.skills.v1` it fails `unsupported` and sends nothing, as do the next three. Needs `chat:read`. |
| `companion_skill_open` | `id,name`; `companion.skill.read` into `companion_skills.opened`. Opening the open skill again reloads it, replacing its content. Fails `skill_not_found`, `skill_too_large`, `skill_content_invalid` (not text) or `skill_symlink`. Needs `chat:read`. |
| `companion_skill_write` | `id,name,content(whole SKILL.md, ≤ 64 KB),expected_fingerprint?`; `companion.skill.write` for an existing skill, then re-reads the list. Pass `opened.fingerprint`: `skill_conflict` means the file changed since it was opened (nothing is written; reload, or omit the fingerprint to overwrite). Also `skill_too_large`, `skill_content_invalid` (frontmatter, name mismatch, no description), `skill_not_found`. Success moves `opened` to the saved text and new fingerprint. Needs `chat:write`. |
| `companion_skill_remove` | `id,name`; `companion.skill.remove`, then re-reads the list and closes the skill if it is open. One already gone succeeds. An older copy hidden behind the removed one shows up in the list with `legacy:true`. Needs `chat:write`. |
| `companion_files_refresh` | `id,shared_by?(""|companion|user, default "" = all)`; first page of `companion.file.list` into `companion_files`. Rows on screen stay until the reply for the same companion and filter, and are cleared for another, whose late reply is dropped. Coalesced with a first page in flight; overtakes a later page. Without `companion.files.v1` it fails `unsupported` and sends nothing. Needs `chat:read` and `repository:read`. |
| `companion_files_more` | `id`; appends the next page. Succeeds without a request while a page is loading, when `has_more` is false, or when another companion is shown. After a failed page it tries that page again. |
| `companion_routine_resolve` | `id,schedule_id,approve`; `companion.routine.resolve`, then re-reads needs-you. Needs `chat:write`. |
| `companion_access_resolve` | `id,request_id,action(allow_once|add|deny)`; `companion.access.resolve`, then re-reads needs-you. Needs `chat:write`. |
| `companion_self_change_resolve` | `id,request_id,approve`; `companion.self_change.resolve` for a `self_change` needs-you card, then re-reads needs-you and the list. Needs `chat:write`. |
| `companion_decision_update` | `id,decision_id,action(snooze|unsnooze|dismiss|retire|obsolete),snooze_ms?,note?`; `companion.decision.update` for a `decision` needs-you card, then re-reads needs-you and the list. Needs `chat:write`. |
| `companion_ask` | `id,text(≤ 16 KB),workspace_id?,thread_id?` (both or neither); `companion.ask` with `context`; sets `companion_crew_index.last_asked`. Needs `chat:write`. |
| `companion_crew_refresh` | `workspace_id,thread_id`; `chat.links.list` for the companion thread into `companion.crew`. A different thread clears the previous crew first. Needs `chat:read`. |
| `companion_transcript_save` | `workspace_id,thread_id,session_id,messages:[{key,role:user|assistant|system,author,body,created_at_ms}]`; appends a live voice transcript to the companion thread. Each non-blank line becomes one `chat.message.append` with `mutation:{request_key:"live:<session_id>:<key>",client_id}` and `message:{message_id:"live:<session_id>:<key>",role,author,body,created_at_ms,updated_at_ms:created_at_ms}`, sent one at a time (registering a client first if needed), so a retry of the same keys never duplicates. At most 200 lines per event; bodies over 8 KiB are cut on a UTF-8 boundary and end with "…". Up to 8 saves queue; the receipt settles when every line is appended (or the first failure). Needs `chat:write`. |
| `companion_brain_switch` | `companion_id?,provider,model,effort?,speed?,brief?` (both non-empty, else `invalid_params`); `companion.brain.switch` (the active companion when `companion_id` is absent; `brief` defaults to true on the daemon). One at a time (`busy`). Sets `companion.brain_switch` to `pending`, then `briefing` (the outgoing brain writes a handoff brief on the same thread, then the daemon switches it) or `switched`, or `failed` with `error_code` (`companion_busy` while a turn runs). A finished switch clears once the open companion thread runs on the new provider or a list shows it. Needs `chat:write`. |
| `schedule_refresh` | `workspace_id?`; `schedule.list` into the `schedules` view (coalesced with a read of the same filter in flight; a new filter supersedes it). Needs `chat:read`; a host without the method sets `supported:false`. |
| `schedule_create` | `name?,prompt,target:ScheduleTarget,repeat:ScheduleRepeat,enabled?,parent_workspace_id?,parent_thread_id?,created_by?`; `schedule.create`. `ScheduleTarget` is `{kind:thread|new_chat,workspace_id,thread_id?,provider?,model?}` (`thread` needs `thread_id`, `new_chat` needs `provider`); `ScheduleRepeat` is `{kind:once|interval|daily,at_ms?,every_minutes?,time?,weekdays?}` (`once` needs `at_ms` > 0, `interval` needs `every_minutes` 5–10080, `daily` needs `time` "HH:MM" and optional `weekdays` 0=Sun…6=Sat, empty = every day). Only the kind's own fields are forwarded. A blank `name` is omitted (the daemon names it from the prompt); otherwise 1–120 bytes. `prompt` 1–16384 bytes, not blank. `created_by` defaults to `mobile`. At most 200 schedules when the unfiltered list is loaded. Violations fail locally (`invalid_prompt`, `invalid_name`, `invalid_target`, `invalid_provider`, `invalid_model`, `invalid_repeat`, `invalid_parent`, `too_many`) with no RPC. Needs `chat:write`. |
| `schedule_update` | `id,name?,prompt?,target?,repeat?,enabled?`; partial `schedule.update` (absent/null fields are unchanged), validated like create. |
| `schedule_delete` / `schedule_run` | `id`; `schedule.delete` / `schedule.run`. `not_found` drops the row; for delete it counts as success. A run sets `schedules.last_run`. |
| `insights_refresh` | `parts:metrics\|limits\|measured\|all`, `range?:24h\|7d\|30d\|all`, `provider?`, `model?`, `tz_offset_min?`, `refresh?`; calls `host.metrics` (5 s), `providers.usage` (20 s), and/or `usage.summary` (6 s) into the `insights` view. Capabilities (`host.metrics.v1`, `providers.usage.v1`, `usage.summary.v1`) gate each RPC so older hosts never receive unsupported calls. Needs `runtime:read`. Never calls fleet overview RPCs (`machines.overview`, `usage.overview`). |

Schedule mutations run concurrently (up to 8, else `busy`); each settles its receipt, patches the row from the returned `schedule` at once, then re-reads `schedule.list` (once more if a read was already in flight). Errors keep the daemon code (`invalid_params`, `not_found`, …) with a local message. All need `chat:write`.
| `voice_providers_refresh` | No extra fields; `voice.providers` into the `voice` view (coalesced). Needs `chat:read`; a host answering `unknown_method` sets `supported:false`. |
| `voice_provider_configure` | `provider,api_key?,model?,voice?,make_default?`; `voice.provider.configure`, one at a time (`busy`). `api_key` (`""` removes, null/absent keeps) travels only in the RPC body: it is excluded from the receipt identity, never stored in state, views or receipts, never persisted or logged. The reply refreshes `voice.providers`. Needs `chat:write`. |
| `voice_session_create` | `provider?,model?,voice?,companion_id?`; `voice.session.create` (45 s timeout) with `reads_approvals: true`: both apps check that a request was read out before a spoken yes counts. It immediately replaces `voice.session` with `{intent_id,status:pending}`, dropping any previous token; on success `status:ready` with the short-lived token, else `status:failed,error_code` (`voice_not_configured`, `voice_key_rejected`, `voice_provider_unavailable`, …). Needs `chat:write`. |
| `attachment_fetch` | `workspace_id,thread_id,message_id,index`; reads one transcript image with `chat.attachment.read` (`local_thread_id`, `offset`, `length` ≤ 512 KiB and within the runtime response cap) chunk by chunk until `total_bytes` (at most 16 MiB) into the `attachments` view under the key `<workspace_id>\|<thread_id>\|<message_id>\|<index>`. Concurrent fetches of one key share a request; at most 4 run at once. `resource_not_found` → `unavailable`, other errors → `failed` with `error_code`. Bytes never enter the cloned state or receipts (the host keeps them beside it) and are never logged. Needs `chat:read`. |
| `attachment_release` | `key`; drops that image's bytes and entry (after the app cached it). Only the 4 most recently completed images stay in memory anyway. |
| `skill_open` | `workspace_id,thread_id,tool_call_id,name`: the chat, the row's `tool.id` and the `name` of one of its `skill_uses` with `open:"file"`. Reads the SKILL.md with `chat.skill.read` (at most 64 KB) into `opened_skill`; the host uses the path it recorded, so no path is sent. Another skill replaces it, and opening the same one again reloads it. Works while the turn is running. Fails `not_found`, `skill_too_large`, `skill_unreadable` or `forbidden` (another companion's private skill). Needs `chat:read`. |
| `skill_close` | No extra fields; clears `opened_skill`. |
| `download_start`, `download_retry`, `download_cancel`, `download_dismiss` | Resumable downloads; see §13. |

`AttachmentInput` (new local type) is `{local_id,name,mime,byte_size,
bytes_base64}`. Platform reads picker data before the event; the core never
opens a picker URI or host path. Bound decoded bytes by advertised attachment
limits and reject oversized inputs before allocating/uploading. Initial API
copies supplied bytes; chunking is on the remote upload, not hidden platform
file callbacks. The view model exposes metadata and upload progress, never
base64 payloads. A cached attachment without bytes after restart requires
reselection; do not silently send only its text. In `draft_set`, an input with
empty `bytes_base64` keeps the current draft's attachment with the same
`local_id` and `byte_size` (restored or pulled-back drafts, text-only edits), so
platforms never hold or resend bytes they cannot read back; any other empty
input is rejected. The composer's model `Choice.favorite` mirrors the desktop
config's `chat.favorite_models` for the selected provider (read-only).

## 6. Queries and new local view models

Required UTF-8 selectors: `hosts`, `operations`, `home`, `workspaces`, `thread:<id>`,
`composer:<thread>`, `terminal:<id>`, plus `attention`, `manage`, `signin` and `downloads` (§13). Thread suffix is a percent-encoded JSON
array `[workspace_id,local_thread_id]`, terminal suffix an encoded session ID;
decode once. This avoids collisions without assuming IDs are globally unique.
`<id>` is a placeholder, not a literal identifier.

Each returns `{api_version:1,revision,data,error}`. `error` is null on success;
unknown selector/resource returns `data:null` and a local typed error.
`state_changed.scopes` uses these exact selectors; `workspaces` invalidates its
history too. `hosts` is announced only when a `Host` field changes (connection,
auth, sync, lifecycle, trust, error, …) and `operations` only when a receipt is
added, settled or evicted, so terminal output or a transcript tail never makes
platforms re-read either. Other selectors are still announced on every commit.
An unannounced selector keeps its last payload except `revision`, so platforms
must not compare revisions across selectors. `revision` is a monotonically increasing local view revision,
not the daemon store revision. Query results are complete immutable snapshots.
Arrays use stable IDs and deterministic order; native widgets diff by ID.
All shapes in this section are **new** local types for K-06/K-09–K-12/K-15.
Fields marked `?` mean nullable, not unspecified data.

| Selector | `data` shape |
| --- | --- |
| `hosts` | `{items:[Host],operations:[Operation]}` (exactly this handle's host). `operations` is kept for older callers and is current only on a direct query; receipt changes do not announce `hosts`. |
| `operations` | `{items:[Operation]}`: every retained receipt (up to 1280, oldest first; [host-skeleton.md](host-skeleton.md)). |
| `home` | `{items:[Pane],loading,stale,incomplete_scopes:[string],error:Error?}`; attention/running order follows web projection, stable ID tie-break. |
| `workspaces` | `{items:[Workspace],loading,stale,error:Error?,history:{query,items:[ThreadSummary],next_cursor:string?,loading,error:Error?}}` |
| `thread:<id>` | `{thread:ThreadSummary,rows:[Row],page:{has_older,cursor:string?,loading},turn:Turn?,approval:Approval?,usage:Usage?,stale,error:Error?}`. A `Row` has an optional `sender:{kind,companion_id,name}` (R6): a companion sent it (stored message, the tail's `user_sender`, or a steer/message event's `sender`). It is null for human rows. A `Row` also has `reactions:[{emoji,count,mine,reactors:[{kind,companion_id?,name?}]}]` (R8), live-updated by `reaction` tail events and `chat_react`. A user `Row` may have `reply_to:{host_id?,workspace_id,thread_id,message_id,quote,author}`: the passage it replies to (stored message, the tail's `user_reply_to`, a steer event, or the optimistic row); `body` is the user's text only. A `Row` may have `system_event:{kind,decision_id,companion_id,companion_name,topic?,state}` (see `SystemEvent` below). |
| `composer:<thread>` | `{draft:{revision,text,attachments:[Attachment],persisted},selection:{provider,model,effort,access,speed},catalogs:{models:[Choice],efforts:[Choice],access:[Choice],speeds:[Choice],slash:[Choice],unusable:[Choice]},mentions:[{path,label}],provider_ready,can_send,can_stop,send_operation:Operation?,followup:Followup?,shell_confirmation:{id,command,cwd}?,error:Error?,reply:{message_id,quote,author}?,can_reply}` |
| `attention` | `{items:[AttentionItem],count,loading}`; K-17 per-thread attention, newest first ([push.md](push.md)). |
| `signin` | `{state:loading|ready|failed|denied|unsupported,available,host,requests:[SignInRequest],browsers:[SignInBrowser],busy_ids:[string],answer?:{intent_id,request_id,outcome:allowed|denied|gone},error?}`: browsers that ask to sign in to this host, oldest first, and those that were let in ([web-sign-in.md](../../../docs/web-sign-in.md)). Read when the connection becomes ready, when the app comes back and when the host says it changed; needs the capability `access.signin.v1` and `device:write`. The host lets only phones approve, so the read waits for this connection's `client_info` report, and a refusal from before a report is asked again after it: send `client_info` at start and on every foreground. Show the feature only while `available`, and prompt only in state `ready`. A host that refuses (`denied`) isn't asked again until the next connection or `signin_refresh`. `SignInRequest.expires_at_ms` is by this phone's clock, and the core drops the request then. Offer to keep the browser signed in only when `SignInRequest.remember`. |
| `manage` | `{operations:[Job],directory:{path,parent?,entries:[{name,path}],suggestions:[string],supported,loading,error?},new_chat:{workspace_id?,selection,providers:[Choice],catalogs,loading,can_create,error?},can_manage_workspaces,can_create_threads}`; D-10. The `Job` shape is `{intent_id,kind,state:pending|succeeded|failed|uncertain,workspace_id?,thread_id?,busy:{pending_turns,running_tasks}?,error?}`. It keeps the latest 16 thread/workspace mutations (not directory or selection intents). Daemon codes the UI acts on (`workspace_busy`, `workspace_archived`, `conflict`, `not_found`, `path_outside_roots`, …) become `error.code`. |
| `companion` | `{loaded,loading,saving,supported,can_edit,revision,active_id,companions:[Companion],busy_ids,last_created?:{intent_id,companion_id},crew:{workspace_id,thread_id,links:[{link_id,workspace_id,parent_workspace_id,local_thread_id,title,provider,status,summary,updated_at_ms,hidden}],loaded,loading,error?},brain_switch?:{intent_id,status:pending|briefing|switched|failed,error_code?,from,to},error?}`. Companions v2: `Companion` is `{id,name,look,shape,color,scope,scope_workspace_ids,autonomy,provider,model,thread_id,workspace_id,orders,sort_index,created_at_ms,updated_at_ms,lead,needs_you,questions_open,routines_freely,effort,speed,setup_state:pending|done}`, sorted by `sort_index`; `revision` is the daemon's integer revision. Unknown `look`/`shape`/`scope`/`autonomy`/`color` values read as `cubby`/`cube`/`all`/`steady`/`auto`; rows without an id are dropped. `workspace_id` is the Companions workspace holding `thread_id` (the daemon's when sent, else the synced thread's; empty until known). `questions_open` counts open questions for the human that `needs_you` leaves out; 0 on an older host. |
| `companion_activity` / `companion_memory` / `companion_needs_you` / `companion_crew_index` | Companions R2 panels: `{companion_id,loaded,loading,has_more,events,error?}`, `{companion_id,loaded,loading,soul,user,memory,topics,journal,error?}`, `{companion_id?,loaded,loading,cards,error?,counts?:{approvals,requests,decisions,questions,total}}` and `{loaded,loading,crew,last_asked?,error?}`. A `companions` change re-reads each loaded panel. Shapes: `CompanionActivityView`, `CompanionMemoryView`, `CompanionNeedsYouView`, `CompanionCrewIndexView` in the generated models. |
| `companion_delegations` | `{companion_id?,loaded,loading,supported,items:[CompanionDelegation],busy_ids,error?}`: standing "let <companion> decide" preferences. An item is `{id,companion_id,runtime_id,workspace_id,workspace_label,decision_type,label,enabled,revision,source_decision_id,created_at_ms,updated_at_ms,pending}`. `supported` is the host's `companion.delegation.v1`: when false, hide the manager and the "Remember" box and keep the one-time delegate. A `companions` change re-reads a loaded view, also the next one. |
| `companion_decision_audit` | `{companion_id?,loaded,loading,supported,has_more,items:[CompanionDecisionAuditItem],error?}`: who decided what, newest first, at most 1000. An item is `{id,companion_id,event,runtime_id,workspace_id,workspace_label,decision_type,delegation_id,decision_id,title,summary,reason,source_thread_id,source_message_id,created_at_ms}`; empty strings mean unset, and the source is unset for a private chat. `event` is one of `delegated_once`, `decided_delegated`, `decided_by_preference`, `decided_autonomy`, `resolved_by_companion`, `escalated`, `escalation_refused`, `returned`, `review_stalled`, `preference_created`, `preference_changed`, `preference_revoked`, or newer. |
| `companion_skills` | `{companion_id,loaded,loading,supported,skills:[{name,description,path,legacy,other_files,fingerprint?,problem?}],total,opened?:{name,path,legacy,content,fingerprint,loading,error?},error?}`: one companion's private skills. `supported` is the host's `companion.skills.v1`; `total` includes skills past the first 64; `problem` is `invalid_frontmatter`, `name_mismatch`, `too_large`, `invalid_utf8`, `unreadable` or newer. A `companions` change re-reads a loaded list but never `opened`: when the listed `fingerprint` differs from `opened.fingerprint`, or the skill is gone from a complete list, it changed on the host and the platform offers a reload. `opened.fingerprint` is empty until its content arrived. Save and remove errors are on the intent's receipt. |
| `companion_files` | `{companion_id,shared_by,loaded,loading,loading_more,supported,has_more,files:[SharedFile],error?}`: files and media shared in one companion's chat, newest share first, one row per `key`, at most 1000. `SharedFile` is `{key,kind:path|image|attachment,name,path,mime,size?,shared_by:companion|user|other,sender_name,shared_at_ms?,earlier,workspace_id,local_thread_id,message_id,image_index?,attachment_id,state:available|missing|elsewhere}`. `path` is on the companion's host; an `image` without a stored copy has one too, but is still opened with `attachment_fetch`. List an `elsewhere` row only when another paired device has its path; a page may hold only such rows or add none, so ask for more until the screen is filled or `has_more` is false (stop on `error`). `loading` is the first page. A `companions` change does not re-read this panel. |
| `companion_catalog` | Static: `{looks:[{id,label,key_role:accent|warning|danger}],shapes:[{id,label}],autonomy,default_look,default_shape,default_color,default_scope,default_autonomy,max_companions,max_name_bytes,max_orders_bytes}` in picker order (Cubby first). `key_role` is the theme role a `#rrggbb` color pins. |
| `schedules` | `{loaded,loading,saving,supported,can_edit,workspace_id?,now_ms,schedules:[ScheduleEntry],busy_ids:[string],last_run?:{intent_id,schedule_id,workspace_id,thread_id,turn_id?},error?}`. `ScheduleEntry` is the daemon schedule flattened: `{id,name,prompt,target_kind:thread|new_chat,target_workspace_id,target_thread_id,target_provider,target_model,repeat_kind:once|interval|daily,repeat_at_ms?,repeat_every_minutes?,repeat_time,repeat_weekdays:[0-6],enabled,parent_workspace_id,parent_thread_id,created_by,next_run_ms?,last_run_ms?,last_status?:ok|queued|failed|late,last_error?,last_thread_id,run_count,created_at_ms,updated_at_ms}` (empty strings mean unset), in daemon order (next run first, disabled last). `now_ms` is the daemon clock of the last list, for skew-free "next run in". `busy_ids` are schedules with a write in flight; `saving` is true while any write runs. Rows without an id are dropped. |
| `insights` | `{supported:{metrics,limits,measured},can_read,metrics?,metrics_fetched_at_ms,metrics_stale,metrics_pending,metrics_failure?,limits:[InsightsProviderUsage],limits_fetched_at_ms,limits_stale,limits_pending,limits_failure?,measured?,measured_fetched_at_ms,measured_stale,measured_pending,measured_failure?,measured_range,measured_provider?,measured_model?}`. Per-host metrics, plan limits, and measured token/cost summary. Offline/disconnected hosts preserve their last good values with `*_stale:true` and `*_fetched_at_ms`. |
| `voice` | `{loaded,loading,configuring,supported,default_provider?,providers:[{id,label,protocol:openai_realtime|gemini_live,configured,key_source:none|environment|verde,model,voice,voices,voice_options:[{id,name,description}]}],session?:{intent_id,status:pending|ready|failed,error_code?,provider,protocol,model,voice,token,expires_at_ms,websocket_url,auth:bearer|query,reasoning_effort,keyterms:[string],instructions,tools:[{name,description,parameters}],companion:{id,name,workspace_id,thread_id}},error?}`. Real-time voice: keys stay on the desktop; `token` is memory-only and is cleared when the app leaves the foreground or the credential is removed. Tool `parameters` is the JSON schema as raw JSON text. `voice_options` are the picker rows in display order (`description` is a short hint such as "Female · multilingual", possibly empty); hosts that send only the `voices` ids get one row per id, named by it. The host always lists the saved `voice`. `reasoning_effort` (xAI `reasoning.effort`, `""` when the host omits it) and `keyterms` (xAI transcription hints, empty strings dropped, at most 100) feed the platform's xAI `session.update`; both are empty for other providers and for older hosts. The platform opens `websocket_url` itself (`bearer`: `Authorization: Bearer <token>`; `query`: the token is already in the URL). |
| `attachments` | `{items:[{key,status:loading|ready|failed|unavailable,mime,total_bytes,data_base64?,error_code?}]}`; `data_base64` only when `ready`. Transcript rows carry `message_id` (stored ID; null for optimistic rows) and each image attachment its `index` within that message, which together form the key. |
| `opened_skill` | `{skill?:{workspace_id,thread_id,tool_call_id,name,path,status:loading|ready|failed,content?,error?}}`: the skill read by `skill_open`, one at a time. `content` is the whole SKILL.md (Markdown), only when `ready`; `path` is for display. |
| `terminal:<id>` | `{terminal_id,workspace_id,label,session_status,attached,cols,rows,next_offset:string?,grid_revision,stale,error:Error?}`; grid cells come from the independent VT snapshot below. |

Supporting shapes:

- `Host`: `{host_id,label,https_url,runtime_id?,instance_id?,phase,lifecycle,
  auth_state,sync_state,capabilities:[string],scopes:[string],retry_at_ms?,
  trust_proposal:{id,origin,spki_sha256,runtime_id?}?,update_required,error?,
  connection,connection_notice}`. `connection` is `ready`, `resuming` (a fresh
  foreground attempt), `reconnecting` (still not ready 15 s into a foreground
  outage), `offline` (backgrounded, no network or not paired) or `failed` (needs
  the user: repair, trust, update or a non-retryable error).
  `connection_notice` turns true 2 s into a foreground outage, or at once for
  `failed`; platforms show no connection status before it.
- `Workspace`: `{workspace_id,label,path,open,panes:[Pane],threads:[ThreadSummary],icon_index:0..15,color_index:0..7,icon_custom,color_custom,recency_ms?,recency_rank}`. Identity slots are the daemon row's `icon_index`/`color_index` overrides when present and in range (`*_custom: true`), otherwise the FNV-1a id hash (`h % 16`, `(h >> 8) % 8`); see docs/workspace-switcher-sidebar.md.
- `Pane`: `{id,workspace_id,kind:chat|terminal|browser,title,thread_id?,
  terminal_id?,status,attention,attention_kind?,started_at_ms?,can_stop}`.
  `attention_kind` is `unread|needs_approval|failed` (K-17). Browser is a
  placeholder only. Never synthesize a working terminal from a missing session.
- `ThreadSummary`: `{workspace_id,thread_id,title,provider,model?,cwd?,open,
  archived,last_activity_at_ms?,status,history_bucket}`. Normalize the existing
  wire seconds timestamp to milliseconds. Buckets use injected wall time.
- `Row`: `{id,role,kind,body,created_at_ms?,delivery:optimistic|streaming|committed|failed,
  attachments:[Attachment],tool:{id,kind,status}?,subagent:{thread_id,title}?,
  citation:{path,line?}?,skill_uses:[SkillUse]}`. K-11 parses `body` through utility queries; unknown
  provider content falls back to readable text, never silently disappears.
- `SystemEvent`: what a row that Verde wrote itself stands for. `kind:"delegation"` means that the
  user left decision `decision_id` to a companion. `state` is `delegated|decided|returned|closed`
  or newer; `topic` is null for a private chat's question. Such a row has `role:"system"`,
  `author:"System"` and a safe `body` ("Delegated to Moss: Map size", or without the topic), never
  the instruction the companion got. Draw one muted line from the event: no bubble, avatar, edit,
  resend, reply or steer style. The core sets it from the host's `system_event`, else from the
  whole message ID (`delegation_event.zig`; text alone never counts). An older host sends no state
  or name: then `state` is `delegated` and the name comes from the companion list, else
  `companion_name` is "" and the body says "a companion". The live turn gets the same row under the
  stored message's ID in place of a user row, which it replaces when saved. In-chat search leaves these rows out. The
  instruction is replaced both when a row arrives and again when a thread view is built. The core
  stores no transcript, so an app that keeps rows on disk must drop those saved by an older version.
- `SkillUse`: `{name,path,companion_id,open:companion|file|none}` (host capability
  `chat.skill_uses.v1`): a skill this row opened, for a "🧩 Using skill: <name>" chip, listed once
  per turn and shown even while tool rows are folded. `companion` opens it in that companion's
  Skills tab (`companion_skill_open {id:companion_id,name}`), `file` sends `skill_open`, `none` and
  anything newer is a plain label.
- `Attachment`: `{local_id,name,mime,byte_size,attachment_id?,reference?,
  uploaded_bytes,status,error?}`; `reference` is daemon-returned, not a phone path.
- `Turn`: `{turn_id,status,after_seq,started_at_ms?,elapsed_ms,stop_pending}`.
- `Approval`: `{turn_id,call_id,title,body,resolution:idle|pending|failed,error?,request?,real?}`;
  `request` is `{kind,text,exact,whole,speaker,says?,notes,warnings}` (below), null from an older host.
- `Followup`: `{id,kind:queue|steer,state:pending|sent_inline|fallback_next_turn,
  delivery:unsent|sending|uncertain|accepted,turn_id,steer_id,next_turn_id,text,
  attachments:[Attachment],paused,can_retry,can_pull_back,error?}`.
- `Choice`: `{id,label,enabled,reason?,favorite}`; IDs preserve provider values.
- `Usage`: `{input_tokens?,output_tokens?,cached_tokens?,cost?,currency?,
  context_used?,context_limit?}`; missing/unreported values remain null, not zero.
- `Operation`: `{intent_id,state:pending|succeeded|failed|uncertain,error:Error?}`.
  Keep asynchronous intent outcomes queryable in the `operations` selector
  even if their screen is no longer focused; observe it, not `hosts`.

## 7. Auth, RPC and sync behavior

K-07 exchanges pairing for a device credential using the existing access
protocol. It saves credentials successfully before token minting. Token refresh
is single-flight, scheduled two minutes before `expires_at_ms`. On 401, refresh
and retry the rejected authorized operation once; a second auth rejection
marks `repair_required` and stops automatic traffic. Transport loss after a
mutation is not proof of a 401 or of non-delivery. Do not re-pair on an ordinary
network failure. WS reconnect always obtains a new single-use ticket.

The existing `PairingGrantExchangeRequest` has no `client_nonce` at the initial
K-03 baseline: A-05 must add idempotent exchange before K-07 enables automatic
exchange retry. Likewise, App Link parsing is K-07 work; do not imply the old
request parser accepts additional fields (it is strict).

K-08 uses `core.status` for initial unpinned discovery, validates runtime
identity/protocol, then includes `target:{runtime_id,instance_id}` on **every**
other RPC, including `core.capabilities`. All RPCs use HTTP `/api/rpc`; WS is
push-only in K-09. The gateway response is decoded by the shared headless codec;
do not invent a JSON-RPC 2.0 envelope or copy the internal `Response.err` field
name into wire JSON. Respect negotiated `RuntimeLimits`, including body/page/
parked-wait caps; large legacy snapshots need an explicit bounded allowance
(up to existing `protocol.MAX_MESSAGE_BYTES`), not unbounded buffering.

A changed instance on the same verified runtime invalidates old callbacks,
volatile state and cursors, and silently triggers handshake + full resync.
Changed runtime identity or TLS pin requires trust intervention. Never replay
an uncertain mutation into a new instance merely because reads resumed.

K-09 requests `core.snapshot` with scopes `workspaces,registry,sessions,turns,
config`, then pages `chat.thread.list`; it does not load every transcript.
Use `CoreSnapshotResult.incomplete_scopes` honestly. Match web
`panesForWorkspace`, `parseWorkspaceLayout`, `mergeThreadCatalogSettings` and
attention ordering. Persisted layout indices use thread `sort_index`, not the
index of a filtered/paginated list. Omitted snapshot scopes do not clear cached
sections. Cursors belong to their query and revision; expiration restarts that
query and de-duplicates by stable identity.

Legacy WS `core.hello`, `core.snapshot` and `core.changes` are decoded from the
existing gateway pushes. Changes contain identities/revisions, not resource
payloads. Coalesce invalidations while refresh is in flight and perform another
refresh if a later change arrived; never advance a cursor beyond incorporated
state. Do not opt into delta mode in K-09. K-16 adds negotiated delta behavior
after A-11 (`sync.md`, "K-16 delta mode"); `expired`, a changed `instance_nonce`, or `revision_expired` requires
a full snapshot and cursor reseed. `instance_nonce` is the registry revision
namespace, not `instance_id` or the TLS pin. Never call the desktop-mirror RPCs
`workspaces`, `panes` or `chat.status`.

## 8. Chat behavior (K-10)

Load `chat.message.list` in pages of 40 with its opaque cursor; fall back to
`chat.thread.get` only for unsupported paging, not arbitrary failures. Merge
older pages by message ID without dropping the current streaming overlay.
Tail with `chat.turn.tail` and `after_seq`, one outstanding tail per turn.
Advance only through applied events, ignore replayed sequence numbers and
resume after recoverable failures. Use `transcript_apply` for overlay assembly;
on `completed`, `failed` or `aborted`, reconcile committed rows before clearing
the overlay. Retention expiry fetches committed transcript/current turn state
before reseeding; do not append duplicate partial output.

Send: freeze draft/settings → optimistic row → `chat.thread.upsert` → each
`chat.attachment.create`, ordered `append` chunks, `commit` → `chat.turn.start`
→ tail. Respect server upload offsets/limits, preserve operation/turn IDs on
safe retry, and retain the draft on failure. Clear only the submitted draft
revision, never newer typing. No host-path upload shortcut. For ambiguous
start/upsert/upload outcomes, reconcile using existing wire idempotency and
read APIs; expose `uncertain` where delivery cannot be established.

Port `followups.ts`: no daemon queue or pull-back RPC exists. Persist a receipt
before dispatch; restore `sending` as `uncertain`, with restored work paused.
Only explicit user retry resumes restored work. Preserve steer/next-turn IDs;
a lost steer response never automatically becomes a new queued turn. Only the
web's explicit pre-acceptance rejection rules permit fallback. Pull-back/cancel
is allowed only for unsent work. Remote image follow-ups queue for the next
turn. Auto-dispatch a locally active queue only after successful parent
completion while foregrounded; aborted/failed parents leave it paused.

Every `send` upserts the thread with `committed:true`, as the web does, so
other clients list a chat created with `thread_create` once it has a message.

Approval comes from the current turn summary/tail (`approvalFromTurn` rules),
not only an approval event. `chat.turn.approve` uses `turn_id`, `call_id` and
`approve|deny`; mark pending and reconcile approval resolved by another client.

`pending_approval` holds `call_id`, `title`, `body` and, from a current daemon,
`request`, which the daemon makes once for every app
(`daemon/approval_request.zig`):

- `kind`: `command`, `file_change`, `tool`, `permissions` or `question`.
- `text`: what will run or change, hidden characters marked. For a question it
  is what `speaker` asks.
- `says`: the agent's own words, always shown with `speaker`'s name and after
  `text`.
- `notes`, `warnings`: Verde's sentences; `warnings` say what is missing, cut or
  marked.
- `whole`: nothing is missing or cut. `more`: how many characters follow `text`.
- `exact`: `text` is the real text. If not, `chat.turn.tail` with
  `approval_text: <call_id>` returns the real one as `approval_text`, for Copy.
- `card`: `{text, cut}`, the same in at most 280 bytes. It is the `summary` and
  `cut` of a companion's needs-you card. With `cut` true such a card offers Deny
  and Open, but no Approve.

Draw `request` when it is there and never look into `body` then; `body` is the
same request for apps that don't know `request`. A `call_id` names one request
of its turn. The daemon takes the first answer and refuses any other with
`not_found`, also an answer to an earlier request.
Shell confirmation precedes `chat.shell.run`. Port web model/effort/access,
usage and history rules, use `provider.slash.list`/`provider.slash.run` and
`workspace.files.search`. Draft changes emit acknowledged persistence effects.

## 9. Pure rendering utilities (K-11)

In addition to string selectors, `vc_host_query` accepts a UTF-8 JSON utility
selector. These calls are pure, do not change view revision and use the same
query envelope/error model. Types here are proposed output types:

- `{utility:"markdown",text}` → `{nodes:[Node]}`. `Node` has
  `{kind,start,end,text?,level?,ordered?,url?,language?,children:[Node],
  citation:{path,line?}?}`. Kinds: document, paragraph, heading, text, emphasis,
  strong, strike, code, code_block, link, image, list, item, quote, thematic_break,
  line_break, table, table_row, table_cell. Raw HTML is inert text. Parse with
  `zig_markdown`; expose citations as abstract targets, never auto-open paths.
- `{utility:"highlight",text,language}` → `{spans:[{start,end,kind}]}` via
  `zig_treesitter`. Unsupported language returns empty spans and plain text.
- `{utility:"diff",text}` → `{files:[{old_path?,new_path?,binary,hunks:[{old_start,
  old_count,new_start,new_count,lines:[{kind,text,old_line?,new_line?,
  spans:[{start,end,kind}]}]}]}]}`. Line kinds: context, add, delete, meta;
  span kinds: add, delete. Match web `parseDiffV2` for `VERDE_DIFF_V2`, using
  `zig_dif` parsing where applicable; malformed input returns a typed error
  so the renderer can show source text.
- `{utility:"diff_index",text}` → `{files:[{path,additions,deletions,start,end,
  patch_start}]}`: byte ranges of each `VERDE_DIFF_V2` record and its patch, so
  large bodies can be rendered one file at a time. Only the selector limit applies.
- `{utility:"signin_link",link,hosts:[{host_id,runtime_id?}]}` →
  `{status:ok|invalid|unknown_host,host_id?,request_id?}`: reads
  `verde://signin?runtime_id=<32 hex>&request_id=<32 hex>` (exactly these two
  parameters, nothing else) and finds the paired host. It only says what to
  show; it never answers a request.
- `{utility:"insights_merge",now_ms,range?,provider?,model?,restricted?,hosts:[InsightsMergeHost]}`
  → `InsightsUsageOverview` (`headless.usage_view.mergeUsage`): stateless multi-host
  deduplication, pace calculation, and measured-usage aggregation executed off the
  serial host thread via `vc_render_query`. Shared accounts deduplicate by
  `(provider, account_key)`, null keys stay per-machine with `shared_uncertain:true`,
  duplicate `runtime_id`s collapse before summing, and reported vs. estimated costs
  stay strictly separated.

Offsets are half-open UTF-8 byte offsets into the supplied source (highlight/
markdown) or the returned line text (diff spans). Native bridges translate to
UTF-16/String indices; offsets never split a code point. Citation and diff line
numbers are one-based; absent numbers are null. Utility calls are bounded by
input/output budgets and never fetch links, files, images or grammars online.

## 10. Terminal handles and pump (K-12)

Proposed terminal ABI uses the same ownership/status rules:

```c
vc_status vc_term_new(const unsigned char *json, size_t len, vc_term **out);
vc_status vc_term_write(vc_term *term, const unsigned char *bytes, size_t len);
vc_status vc_term_resize(vc_term *term, uint16_t cols, uint16_t rows);
vc_status vc_term_snapshot(vc_term *term, vc_buf *out);
vc_status vc_term_scroll(vc_term *term, int32_t delta_rows);
void vc_term_free(vc_term *term);
```

Constructor JSON is `{api_version:1,cols,rows,scrollback_rows}`; dimensions must
be positive, scrollback bounded. Write consumes raw VT bytes (not necessarily
UTF-8), retaining partial escape/UTF-8 sequences in libghostty-vt. Scroll uses
positive rows toward older history, negative toward live bottom and clamps.
Resize changes only the local emulator; platform also sends `terminal_resize`
to the host to request `session.resize`. A terminal handle is not a remote PTY
and freeing it never kills the daemon session. Use the desktop's dependency pin.

Snapshot returns `{api_version:1,revision,cols,rows,scroll_offset,scrollback_rows,
reply_bytes_base64,reverse_video,vt_modes:{application_cursor,bracketed_paste},cursor:{row,col,visible,shape},cells:[Cell],title}`. Cells are
row-major, exactly `cols*rows`; `Cell` is `{text,width,fg,bg,bold,italic,
underline,strikethrough,inverse}`. Width is 0 for continuation, 1 or 2 for a
leading cell; colors are resolved `#RRGGBB`; row/col are zero-based. Cursor
shape is block, underline or bar. This is a new renderer model, not a direct
export of libghostty internal structs. Return a full visible grid initially;
future dirty-region optimization must be additive. Snapshot is read-only for
the grid; its reply-byte queue is drained only after successful output
allocation, so the same generated reply is not sent repeatedly. Never log
grid contents.

Host pump uses `session.tail {id,offset?,max_bytes}` and response `next_offset`,
`text`, `running`, `truncated`. Omit offset on initial replay; trim that replay
using `alignPtyStream` rules, without deriving the daemon offset from trimmed
text length. Emit one `terminal_output` at a time; commit next offset only on
`terminal_applied`. On failure retry/reset rather than skip bytes. On truncation
or new session, reset emulator and replay. Poll at 160 ms with new output,
1 s while idle, only for attached terminals in the foreground. Resume from
known offsets on reconnect; a recreated VT requires a fresh initial replay.

The platform routes `terminal_output` to its terminal handle and publishes a
new grid snapshot; it performs no PTY parsing. Key encoding belongs in the
core: Ctrl character mapping, Alt escape prefix, named Escape/Tab/Enter/
Backspace/Delete/arrows/Home/End/PageUp/PageDown, and paste chunks of at most
4096 UTF-8 bytes without splitting code points. Preserve order, never retry
ambiguous input automatically. The two boolean `vt_modes` flags come from the
latest VT snapshot and accompany `terminal_input`: application cursor selects
SS3 versus CSI arrows; bracketed paste wraps the complete paste once with
start/end markers, not once per chunk. The platform forwards these flags
without encoding keys itself. Terminal replies to device-status queries are
returned as `reply_bytes_base64` by `vc_term_snapshot` (drained on snapshot);
the adapter submits a `terminal_reply` event with `terminal_id,bytes_base64`.
That event is distinct from a user intent and routes the raw reply through
`session.write`, with no logging or automatic replay.
Use `session.create/resize/write/kill` only. A-02 deliberately leaves desktop
`terminal.*` unmapped for paired devices. K-12 implementation details and
bounds are in [terminal.md](terminal.md).

## 10a. Push and attention (K-17)

`vc_status vc_push_open(const unsigned char *json, size_t len, vc_buf *out)`
is a pure function that needs no host handle, for notification extensions. It
takes the envelope plus the stored push records and returns a
`PushNotification`. Any decrypt failure returns a generic model, never an
error status. Registration, the attention state machine and the record
formats are in [push.md](push.md).

An opened notification about a companion's thread, or a crew chat under one,
carries `companion: {id,name,look,shape,color,crew}` (null otherwise). Unknown
look, shape or color values read as `cubby`/`cube`/`auto`, and `title` already
names the companion, so show it unchanged.

## 11. Errors and recovery

The new local `Error` is `{domain,code,message,failure_kind?,retryable,
retry_after_ms?,intent_id?,rpc_code?,delivery:rejected|uncertain|null}`.
Domains: input, lifecycle, transport, auth, identity, protocol, rpc, storage,
resource. Messages are sanitized for UI; diagnostics log only fixed codes.
Daemon `protocol.Error.code`/structured data are interpreted in the core;
unknown daemon error codes remain visible as an RPC error, never success.
`failure_kind` uses existing `connection.FailureKind`: authentication, network,
server_unavailable, identity, protocol, wrong_service, resource. Only network
and server_unavailable have general automatic reconnect eligibility; retrying
a connection does not authorize replaying a mutation.

Distinguish malformed local API calls (nonzero `vc_status`, no state change)
from a valid intent rejected by policy/daemon (successful handle call with a
failed `Operation`, invalidated query and no unauthorized effect). Unknown
query/utility errors use the query envelope. Missing scopes disable affected
controls and return typed denial; they do not trigger re-pair loops. Protocol
or `mobile.min_client` incompatibility sets `update_required`. Resource limits
must fail visibly, not truncate transcripts or acknowledge unprocessed bytes.

## 12. Existing code anchors and implementation checks

These are existing sources, not proposed mobile type definitions:

| Contract | Existing source / names |
| --- | --- |
| RPC envelope, errors, target, limits | [protocol.zig](../../headless/src/protocol.zig): `Request`, `Response`, `RequestTarget`, `Error`, `StatusResult`, `RuntimeLimits`, `MobileCompatibility`; `core.status`, `core.capabilities` |
| Snapshot and transcript paging | [store_protocol.zig](../../headless/src/store_protocol.zig): `CoreSnapshotRequest`, `CoreSnapshotResult`, `ThreadListRequest`, `ThreadListResult`, `MessageListRequest`, `MessageListResult`, `ThreadGetRequest`, `ThreadGetResult`, `ThreadUpsertRequest`, `TurnRecord`; `core.snapshot`, `chat.thread.list`, `chat.message.list`, `chat.thread.get`, `chat.thread.upsert`, `chat.shell.run` |
| Feed | [changes_protocol.zig](../../headless/src/changes_protocol.zig): `ChangeEntry`, `ChangesResult`; `core.changes`. Gateway `core.hello`/snapshot/change push framing: [http.zig](../../web_app/src/http.zig) |
| Auth | [access_protocol.zig](../../headless/src/access_protocol.zig): `PairingGrantExchangeRequest`, `PairingGrantExchangeResult`, `RuntimeEndpointMetadata`, `AccessTokenResult`, `WebSocketTicketResult`, `requiredScopeMaskForRpc`; auth/discovery paths and protocol headers |
| Chat turns and terminal dispatch | [sessionizer.zig](../../desktop/src/terminal/sessionizer.zig): `chat.turn.start`, `chat.turn.tail`, `chat.turn.cancel`, `chat.turn.steer`, `chat.turn.mid_task_reply`, `chat.turn.approve`, [ipc/server.zig](../../desktop/src/ipc/server.zig) owns `terminal.open`; [dispatch.zig](../../headless/src/dispatch.zig) also records headless methods |
| Attachments | [attachment_protocol.zig](../../headless/src/attachment_protocol.zig): `chat.attachment.create`, `chat.attachment.append`, `chat.attachment.commit` |
| Catalogs | [providers_protocol.zig](../../headless/src/providers_protocol.zig): `provider.models.list`, `provider.slash.list`, `provider.slash.run`; file search: [dispatch.zig](../../headless/src/dispatch.zig), `workspace.files.search` |
| Sessions | [session_protocol.zig](../../headless/src/session_protocol.zig): `Method`, `SessionStatus`; [pty.ts](../../web_app/web/src/lib/pty.ts) for tail offsets and `alignPtyStream` |
| Shared extraction inputs (K-04 may move these) | [connection.zig](../../desktop/src/runtime/connection.zig): `Phase`, `FailureKind`; [pin_controller.zig](../../desktop/src/runtime/pin_controller.zig); [transcript_apply.zig](../../desktop/src/chat/transcript_apply.zig) |
| Web behavior to port | [store.ts](../../web_app/web/src/lib/store.ts), [followups.ts](../../web_app/web/src/lib/followups.ts), [models.ts](../../web_app/web/src/lib/models.ts), [usage.ts](../../web_app/web/src/lib/usage.ts), [history.ts](../../web_app/web/src/lib/history.ts), [ChatPane.tsx](../../web_app/web/src/ui/ChatPane.tsx) (`parseDiffV2`) |

K-06 harness must prove input/output ownership, ordered effects with out-of-order
completions, timer replacement, duplicate/stale callbacks, shutdown, invalid
JSON and atomic allocation-failure behavior. K-07 adds lost pairing response,
storage failure, trust and single-flight refresh fixtures; K-08 adds identity
restart and uncertain-mutation fixtures; K-09 adds legacy push/paging fixtures;
K-10 adds transcript/follow-up/approval replays; K-11/K-12 add golden render/VT
fixtures. Use temporary state and recorded fixtures from a temporary daemon,
never the user's daemon or live providers. K-13 checks every actual outgoing
method against `requiredScopeMaskForRpc`; method existence does not imply
paired-device authorization before A-02.

Review decisions: one host per handle; explicit storage acknowledgements and
cancellation; platform time/entropy; decimal local 64-bit counters; pure utility
queries; separate VT handles with acknowledged byte delivery; no mutation
replay after uncertain delivery. No blocking product decision is required.
A-05 exchange nonce and A-11 delta protocol remain their owning tasks' wire
additions, not invented existing RPCs. Future terminal protocols beyond the
two specified mode flags require an additive extension and matching fixtures.

## 13. Resumable downloads

`file_open` (previews, media, HTML) is a short request that ends with its
viewer. A **download** is separate: it outlives the viewer, a lost connection
and a dropped transport, resumes from the last byte on disk, and never joins
bytes of two versions. The core ([downloads.zig](../src/downloads.zig)) decides
what to request, whether a response may be joined, when to retry and when to
give up. The platform moves bytes and reports facts; it makes no such decision.

### Intents

| Intent | Payload |
| --- | --- |
| `download_start` | `download_id,path,transport:app\|system,resume?:{received,total?,validator?,saved:[{start,end}],attached:[{start,end}]}`. `download_id` is chosen by the platform (`[A-Za-z0-9_-]{1,64}`), names its private partial file and is never reused. `path` is what `file_open` takes: an absolute host path or a `verde-attachment:` video reference. `resume` continues a file saved by an earlier process. Fails with `invalid_path`, `unavailable` (not paired) or `busy` (same ID, or 16 unfinished downloads). |
| `download_retry` | `download_id`; a `failed` download continues from its saved bytes with a fresh retry budget. |
| `download_cancel` | `download_id`; ends it and deletes its bytes. Final, also when it races with the last byte. |
| `download_dismiss` | `download_id`; removes a finished, failed or cancelled entry **and its private file**. Send it after the finished file has been copied to its destination. |

Their receipts say only that the intent was accepted; the outcome is in the view.

### View: selector `downloads`

`{items:[Download]}`, oldest first. `Download`: `{download_id,path,state,received,
total?,transport,fallback?,waiting_for?,can_resume,error?}`.

| `state` | Meaning |
| --- | --- |
| `waiting` | Not started yet. |
| `downloading` | Bytes are arriving: `received` of `total`. |
| `reconnecting` | Was running and will continue by itself from the bytes already saved. |
| `finished` | The private file is complete (`received == total`). |
| `failed` | `error.message` is the reason in plain words. `error.retryable`: show Retry. `can_resume`: Retry continues from `received`; otherwise it starts over. |
| `cancelled` | The user ended it; its bytes are gone. |

`waiting_for` explains `waiting`/`reconnecting`: `network`, `host` (not connected),
`app` (verde must be open), `queue` (two `app` or four `system` downloads run at a
time). In `system` downloads `received` is the saved slices plus the bytes arriving
in others, so it drops when a slice fails and has to start again. `fallback` is set when a
`system` download continues as `app`: `host_too_old` (the gateway has no file
passes) or `not_supported` (attached videos have none). `transport` then says
`app`: tell the user it runs only while verde is open.

Error codes: `forbidden`, `not_found`, `unauthorized`, `identity`,
`storage_unavailable`, `timeout`, `connection_lost`, `server_unavailable`,
`file_changed`, `host_file_too_large`, `invalid_response`. Progress announces only
`downloads`, never chats or workspaces.

### Effects

| Effect | Executor contract |
| --- | --- |
| `download_fetch` | `effect_id` names the **attempt**. `download_id,transport,attach,url,headers,offset,end?,total?,validator?,idle_timeout_ms,tls`. Send one GET with exactly these headers. `app`: one attempt at a time, from `offset` to the end of the file; `end`, `total` and `validator` are null. `system`: one slice, file bytes `offset..end` (`end` **exclusive**), of the version `validator` with `total` bytes. |
| `download_write` | `request_id` (the attempt), `download_id,offset,truncate,total,validator?,progress_interval_ms`. Permission to write that attempt's body, its first byte at `offset`. With `truncate` (`app`), first cut the file to `offset`. Without (`system`), other slices may already be saved behind it: never cut the file. |
| `download_stop` | `request_id`; end that attempt, **keep** its bytes, then report `download_done`. Unknown or finished attempts are ignored. |
| `download_delete` | `download_id,restart`; end **every** attempt first, then delete the bytes and the list of saved slices. Report nothing. Idempotent. `restart: true`: the file changed or its bytes can't be used, and the download goes on or can be retried under the same ID, so keep its record (path, destination); `download_fetch` may follow in the same batch. `false`: it is over, delete the record too. |

### Platform events

| Event | Payload |
| --- | --- |
| `download_response` | `effect_id,status,headers:[{name,value}]`, once per attempt, before any byte is written. Include at least Content-Length, Content-Range, Content-Encoding, ETag, Last-Modified, X-Verde-Slice and X-Verde-File-ETag, as received (names match in any case). |
| `download_progress` | `effect_id,position`: absolute file position on disk, at most every `progress_interval_ms`. |
| `download_done` | `effect_id,position,error:TransportFailure\|null`: exactly once per attempt, also after `download_stop` (kind `cancelled`). `position` is where this attempt's bytes in the file end once they are written out: the file's length for `app`, and `end` for a complete slice. |

### What a platform must do

1. Keep one private file per `download_id`, outside backups, shared storage and
   caches the OS may empty mid-download. Never log its name, path, URL or headers.
2. On `download_fetch`, enforce the TLS pin as in §4, follow **no** redirects, add no
   cookies, transparent decompression or automatic retry, and set no total time
   limit. If nothing arrives for `idle_timeout_ms` (connecting and waiting for
   the headers included), end an `app` attempt as `timeout`. `system` slices don't
   use it: most of them wait silently for their turn (below).
3. Report `download_response` for every status and then **wait**: write nothing
   before `download_write`. The core answers in the same batch, with
   `download_write` or `download_stop`.
4. Write at positions from `offset`, not by blind append. Keep state per attempt
   (`effect_id`), never one global "current download": several run at once, and a late
   callback of an old attempt must not touch the new one's bytes.
5. Report `position` only for bytes already written. Report a failed write (full
   storage) as `resource/unavailable`, a certificate or pin failure as kind `tls`,
   a dropped connection as `network`, a stall as `timeout`. A body shorter than
   Content-Length is an error too; the core compares sizes in any case.
6. After `download_stop`, let go of the file before `download_done`: the next
   attempt may arrive in the same batch.
7. Pass `now_ms`/`wall_time_ms`, `network_changed`, `foreground` and `background`
   as before. While the core is in the background, `app` downloads pause and
   keep their bytes. A platform that keeps running with the user's consent
   (Android's user-initiated job) delays `background` meanwhile, as it does for a call.
8. When `finished` appears, export the private file, then send `download_dismiss`.
   If the destination can't be written, keep the file and offer another
   destination; nothing has to be downloaded again.
9. `shutdown` stops `app` attempts; the OS keeps `system` tasks. At startup delete
   every private file that is not passed back through `resume`; the core persists
   nothing about downloads.
10. Sign-out, removing the host, a revoked pairing and a changed host identity
    arrive as `download_delete`.

To continue an `app` download after process death, persist `download_id`, `path`, `transport` and the last
`download_write`'s `total` and `validator` with the file, then send
`download_start` with `resume.received` = the file's length. Without `total` and
`validator` the core starts over.

### `system`: iOS's background downloader

**The access token never goes to the system downloader**, whatever the host's
version. It lives 15 minutes, while the OS keeps a task's headers for as long as
the task waits. The core first trades it for a **file pass** (`POST /api/file/pass`;
[gateway contract](../../web_app/README.md#file-passes)): read-only, bound to this
phone, this file and this version of it (size, modification and change time,
inode), valid for one hour. Only the pass is in a `system` attempt's `headers`.
Getting one needs verde open. The pass is a secret: it belongs in that request
only, never in a URL, a record or a log.

**Slices.** The answer with the pass names the file's size and ETag, so the core
cuts the file at once: 8 MiB each, longer for files over 512 MiB so that there are
at most 64. It emits one `download_fetch` per slice, all in one batch, because the
OS delays tasks created in the background. Each slice is in the URL
(`from`, exclusive `to`) and answered by a complete **200** whose Content-Length is
the slice. Requests carry no Range or If-Range, and answers no Accept-Ranges, ETag or
Last-Modified, so the OS has nothing to resume by and restarts a broken slice
from its first byte. The gateway ignores a Range the OS adds anyway. The slice and
version are in `X-Verde-Slice: <from>-<to>/<total>` and `X-Verde-File-ETag`, which the
core compares before anything is written; a 206 is never accepted.

**Slices wait for their turn.** The gateway sends one slice per pass at a time, the
lowest `from` first, and at most four at once to one phone, not counting ones that
have stood still for a minute. The requests for the others stay open and get nothing,
not even headers, until their turn comes; at 1 Mbit/s one slice takes more than a
minute. That is normal, not a stall: `idle_timeout_ms` doesn't apply to them. The OS
may still drop a waiting request after about a minute, whatever timeout the app asked
for. The iOS simulator does after about 65 s, and was seen to send it again by itself,
under the same task number and without reporting anything; the platform does nothing
about that. As a protection in case the OS does give a slice up
(`NSURLErrorTimedOut`), or a proxy on the way ends the wait, report that as `timeout`
or `network`: for a slice that was still waiting it costs the download nothing
(below). So a dropped link costs the slice being sent and what was buffered on the
way, not a part of every slice. Asking for a slice again replaces the older request
for it. The gateway repeats all its checks when the turn comes, so 401, 403 and 412
can also arrive after a long wait. It ends a transfer when the phone's side takes no
more data for 15 minutes.

What the platform does, besides the list above:

- Create one background `URLSession` download task per `download_fetch`, for all of
  them at once, with exactly the given headers. **Before** resuming a task,
  persist in the download's record `total`, `validator` and the slice (`offset`, `end`),
  and tie the task to it (for example `taskDescription` = ID, `offset`, `end`).
- Background sessions give no response callback for download tasks: report
  `download_response` on the first `didWriteData`, or on completion if that comes
  first. A status other than 200 has an error body, never file bytes.
- The OS writes its own temporary file. Until the task ends, report progress as
  `position` = `offset` + bytes received. If the OS restarts the slice, `position`
  goes back; the core keeps showing the highest one.
- On completion move the temporary file somewhere private inside the delegate
  callback and wait for `download_write`. Copy it into the partial file **at**
  `offset` (slices finish in any order; the file may have holes), flush it, only then
  add the slice to the record's saved list, delete the temporary file, and report
  `download_done` with `position` = `end`. If the body is not exactly `end - offset`
  bytes long, don't add it, and report `position` = `offset` and `network`. In that order a crash can lose a slice but
  never claims one that isn't there. Any other end reports the failure with
  `position` = `offset`; nothing of a partial slice is kept.
- `download_delete` cancels all of the ID's tasks, deletes the partial and temporary
  files and empties the saved list **before** later effects of the batch run.
- Don't trust the partial file's length: the last slice may be saved first. The
  download is complete only when the view says `finished`.

After a relaunch, recreate the host, restore the pairing, then send `download_start`
with `transport: system` and `resume`:

| Field | Value |
| --- | --- |
| `total`, `validator` | From the record. Without both the core deletes and starts over. |
| `saved` | Every slice in the saved list. |
| `attached` | Every slice whose task the session still has, or that finished without `download_done` having been reported. A slice is in `saved` or `attached`, never in both. |
| `received` | Not used. A download that fell back to `app` is recorded as `app` and continues with `transport: app` and its `received`. |

The core answers with one `download_fetch{attach:true}` per attached slice, with empty
`url`/`headers`, at once and without a connection, also in the background. Bind that
`effect_id` to the existing task by `offset` and report as usual; the pin stays the
one the task was created with. If the task is gone, report `download_done` with
`position` = `offset` and `cancelled`. Slices in neither list are fetched when verde is
open and has a new pass.

What happens when something goes wrong:

- **The rule:** a slice that was accepted and then breaks counts, and so does an
  answer that can't be used (such as a 206) or that says the host failed (500,
  505–599). Every other failure of a slice is free: a `timeout` or lost connection
  before the answer, a refused connection, 408, 425, 429, 502, 503 and 504. What ends
  a download that gets nothing is five minutes without anything from the host.
- **A failure that counts** may have cost a whole slice of mobile data. The slice is
  asked for again after about 0.5, 1, 2, 4 and 8 s; its sixth such failure without any
  slice of the download being saved in between fails the download. Saved slices stay,
  and Retry fetches the missing ones.
- **A free failure** is repeated after about a second if the slice had waited for at
  least 30 s, as when the OS or a proxy gives up one whose turn hasn't come. One that
  is refused sooner is repeated after about 1, 2, 4, 8 and 16 s, then every 30 s. A
  saved slice lets all the others go at once. When the host is connected again after a
  drop, whatever waits after a free failure goes at once, but at most once a minute.
- **A pass request that gets no answer**, or 502, 503 or 504, is free in the same way.
  Other answers are not: 408, 425, 429, 500 and 505–599 are retried five times in a
  row, after about 0.5, 1, 2, 4 and 8 s.
- **Nothing arrives at all:** with verde open and nothing else to wait for, the
  download fails with `timeout` once neither an accepted answer nor a byte has arrived
  for five minutes, for any `system` download of this host: they share its turns, so
  one that waits behind another isn't stuck. The core measures this itself and doesn't
  rely on the OS's timeouts. Retry continues.
- **In the background** slices are asked for again at once, with the same pass while
  that is valid, because a suspended app may see no timer. One that is refused four
  times in a row, each time within 30 s, waits for its delay (8, 16, then 30 s) there
  too, so a dead link causes no busy loop while verde still runs. If verde is
  suspended meanwhile, that slice is asked for when verde is next woken, at least 30 s
  after the last try by the phone's wall clock, or opened. The OS wakes verde only for
  tasks it still has: without any, the slice waits until verde is opened. Silence
  isn't judged in the background; the pass ends the repeats after an hour. Should the
  OS give slices up while verde is suspended, they are asked for when it next wakes
  verde, and it may delay those.
- **The pass expires** (401): saved slices stay, tasks still waiting at the gateway end one
  by one, the slice being sent goes on, and the download waits (`waiting_for: app`)
  until verde is open to get a new pass. A
  fresh pass that is refused too is `unauthorized`.
- **The file changes** (412, or a new pass for another size or ETag):
  `download_delete{restart:true}`, then all slices again with a new pass.
- **The phone is unpaired, or loses `repository:read`** (403): `forbidden`.
- **The gateway has no passes** (404 or 405 without `file_not_found`): the download runs
  as `app` with `fallback: host_too_old`, inside the app and only while it is open.
  The platform does nothing but show it, and records `transport: app`.

### Core rules (for reference)

- `app` resume sends `Range: bytes=<received>-` and `If-Range` with the strong ETag, or
  Last-Modified from gateways without ETags. Weak ETags are ignored.
- 206 is joined only if start, last byte, total and validator all match. 200, another
  total or another validator starts from zero. 416 finishes only when every byte
  of the same version is present. More than five versions in one download fail.
- A dropped or stalled `app` attempt, 408, 425, 429, 500 and 505–599 back off and
  retry, five times in a row; an attempt that adds 64 KiB resets the count. Waiting
  for the network or host costs nothing. After three failed connections in a row the
  core re-checks the host connection once, without a new count.
- **502, 503 and 504 mean "not right now"** and use up no retry, in either transport.
  A proxy such as Tailscale Serve answers so while verde restarts, and the gateway's
  own 503s pass too. The next try comes after about 1, 2, 4, 8 and 16 s, then every 30
  s. A `system` download has its five minutes. An `app` one re-checks the host
  connection at the third such answer in a row. If the host is really away, it waits
  with `waiting_for: host` for as long as that takes. If the host is connected and
  still answers so for five minutes, the download fails with `server_unavailable`, and
  Retry continues: verde restarts in far less, so waiting longer would only hide that
  something is wrong.
- 501 isn't repeated: a host that doesn't know the request won't learn it by waiting.
- 409 and 412 mean another version and start from zero. 401 gets one fresh token (or pass). 403, 404/410, a TLS identity failure and
  full storage are not retried automatically.
- A file edited while it is being sent: before the last bytes the gateway checks the
  open file again and drops the connection if it changed, so the copy is never
  complete; the next attempt sees the new version.
- Known limits: older gateways don't make that check, and send only Last-Modified, so
  a change of equal size within one second can't be seen. The check trusts the
  file system's times: writes through a memory map may show up late, and on Linux
  before 6.13 so may a write within a few milliseconds of the previous look.
  A single very large write into the same file can go unnoticed: Linux sets the times
  when the write begins, so a pass issued, or a slice sent, while it runs may mix old
  and new bytes under one version. Building to a new file and renaming it is safe.
  Unpairing refuses the next request and every slice still waiting, but doesn't cut a
  response already running. A `system` download that takes longer than an hour needs
  verde open again for a new pass.
  A link that never carries one slice in one piece can't finish a `system` download; it
  fails after the sixth broken attempt, or later if other slices get through.
  The gateway sends at most 16 slices at once to all phones together. While other phones
  hold all of those places, a waiting download gets nothing and fails after five minutes,
  although nothing is wrong with it; Retry continues.

## Per-chat Git changes (mobile)

Selectors: `git_summary:<workspace_id>` → `GitSummary`, `git_status` →
`GitStatusView` (active chat branch facts), `git_review` → `GitReviewView`.
Summaries include thread/file/addition/deletion/attention counts. Cached counts
stay visible while refreshing. Reviews include frozen files/hunks, generated
message/branch, operation results and scope flags. Only one mutation/review is
active per host; opening a different review cannot replace an unresolved write.

Intents (standard timestamps and unique `intent_id` apply):

- `git_summary_refresh(workspace_id)` subscribes a workspace summary.
- `git_status_refresh(workspace_id, thread_id)` reads active-chat branch facts.
- `git_review_open(workspace_id, thread_id)` freezes changes for review.
- `git_message_generate(review_id, selections?)` generates/regenerates a message.
- `git_commit(review_id, message, selections, push=false, new_branch=false,
  branch_name?)` commits the selection; new branch uses the generated branch
  suggestion or the daemon's message-derived fallback.
- `git_push(workspace_id, root)` pushes a repository whose current status has
  `ahead > 0 && has_remote`; the core creates and retains `request_id`.
- `git_pull_push(workspace_id, root)` is available after a rejected push.
- `git_retry()` explicitly checks an unresolved commit/push after automatic
  recovery attempts stop. UI availability is `GitReviewView.can_retry`.
- `git_config_set(commit_message_provider?, commit_message_model?,
  commit_default_action?)` fails `scope_denied`; settings remain owner-only.

Create pull request (`git.changes.pr_*`, see headless `git_changes_protocol.zig`
"Pull requests"; selector `git_pull_request` → `GitPrView`, one flow per host):

- `git_pr_prepare(workspace_id, thread_id, root?)` checks the chat's pushed
  branch (60 s). An open PR for it lands as `state: created` with
  `result.existing`; otherwise `ready` with `prepared` (branch, base,
  repository, commit subjects) and `suggestion` (title, blank line, body) from
  the commits, then the core asks `pr_message` (150 s) and replaces the
  suggestion with the model's text (`suggestion_source: model`,
  `suggestion_revision` bumps). Clients fill one field with the suggestion and
  replace it on a new revision unless the user edited it, or when
  `suggestion_explicit` (a ↻ request) is set.
- `git_pr_message()` asks for the text again (explicit).
- `git_pr_create(text, draft=false)`: first line is the title, the rest the
  body (≤ 256 / 60 KiB bytes). A blank `text` uses the suggestion, waiting for
  it while it is being written (`pending_draft`). It is a mutation that is never
  replayed: an uncertain response re-runs `pr_prepare`, which finds the PR if
  it was opened. Requires chat:write + repository:read (`can_create`).
- `git_pr_close()` resets the flow (refused while `creating`).

Errors carry the daemon's one-line message verbatim (`error.message`, e.g.
"GitHub CLI is not signed in. Run `gh auth login`, then try again."); the rpc
layer keeps `remote_message` only for `git.changes.pr_*`. A host without these
methods gives `unsupported` and `supported: false`. `GitStatusView` adds
`pull_request_root` (a pushed GitHub feature branch ahead of its default, from
`RepoStatus.github`/`ahead_of_default`) and `pull_request_url` (a PR this
process opened or found for the branch, in memory, at most 16); clients offer
Create or Open from there. `GitReviewView.pull_request_root` names the root a
successful commit/push to a GitHub feature branch offers Create for (desktop's
push toast rule, from status cached before the push).

`repository:read` gates reads/generation. `can_commit` requires **chat:write AND
repository:read** (Chat and Full presets); Monitor is read-only.
`can_configure` is always false. Configuration is read from `config.chat`.
Routes come from the synced catalog; remote-runtime chats are unsupported.
Selections are `[{root, files:[{path, hunks?}]}]`. Omitted hunks select whole files.
Paths and hunk indices must exist in the frozen review. Binary, truncated and
non-selectable files allow whole-file selection only. UI defaults must exclude
unassigned edits; shared/unclear/unassigned files require the full review sheet.

Subscribed summaries and active status refresh on focus/foreground, accepted
`chat.turn` journal entries and successful writes. Reads coalesce; there is no
refresh polling loop. Status reads do not fetch from remotes. Branch facts also
arrive with reviews, including default-branch detection for confirmation.

RPC deadlines remain 15 seconds for normal reads, 30 seconds for local commits,
and 120 seconds for model generation or commit/push/pull-push network operations.
Provider startup and remote Git operations can legitimately exceed 15 seconds.
`rpc.Options.timeout_ms` is bounded to 1–180 seconds. Review hunk text is capped
at **min(128 KiB, max_response_bytes / 16)**, leaving room for JSON escaping and
file metadata. Transport response caps are unchanged; oversized responses fail
visibly rather than silently truncating whole-file lists.

A commit retains its exact review ID, message, selections, push and branch
options. Ambiguous responses or `in_progress` retry **that identical action**,
never a newly generated review, at a two-second interval, at most three times.
Further recovery requires `git_retry`. Commit recovery stops one hour after
review request start; push recovery stops ten minutes after its first request.
Both use monotonic event time. Auth 401s are not automatically replayed. Definitive
errors settle the receipt. `review_expired` and `changed_since_review` re-review;
`head_moved`, identity and branch-creation errors require explicit user action.
Pull & push is not idempotent and never retries automatically. No new user action
is started automatically. Recovery state is in-memory only; after process death,
users must refresh/check the repository before starting another action.

The daemon's git transcript notice is an ordinary system row with author `git`;
unknown added fields/row kinds remain tolerated. Native UI renders the notice
quietly rather than as a conversation bubble.

### Staged daemon protocol verification

The owner-authorized Git protocol is currently uncommitted in the daemon owner's
checkout. Until its allowlist lands, the audit uses a narrow fixture for these
seven exact RPC names/scopes. Once `git.changes.summary` is mapped, all seven must
match the real scope table; missing/different mappings fail. This does **not**
claim deployed-daemon compatibility. Git workflows use offline response fixtures;
the existing loopback contract suite remains unchanged. Real-device Git checks
must wait for the owner's daemon relaunch and use a scratch workspace only.

Thread views also expose `orchestration`: linked child chats (workspace-qualified IDs, title,
provider/model, status and label, needs-you flag and last activity), loading/error state, active
counts, and the shared waiting title/summary. Hidden links are excluded; children sort by newest
activity then link ID. While foreground and connected, the focused chat refreshes through
`chat.links.list` at desktop's cadence (2.5 seconds active, 6 seconds settled, 20 seconds empty);
it is asked first and `focus`/`thread_open` ask at once, which is also how a failure is retried.
Other open chats are only read while the host's `orchestrating_chats` names them (companion chats,
which it leaves out, and hosts without the list: always) or their last answer still had working
agents, at most four reads at a time. When a chat is shown as failed, the kept chats are read once
more, since it may be the agent of one of them. At most 256
chats are kept; closed and archived ones leave, and the focused chat always gets a place. Home and workspace thread/pane rows expose `orchestration_subtitle`; a linked
child awaiting provider approval makes its parent `needs_you` in the C11 classifier.
The same rows carry `orchestrating_label` ("Orchestrating: 2 chats working", else empty) from the
host's `core.snapshot` `orchestrating_chats` list: every chat with working linked children, without
a read per row. Native lists show the orchestrating icon exactly when it is non-empty. Companions
are never listed, and hosts that predate the list show no icon.
Private child blockers appear as ongoing work with no summary. Only explicit human questions
appear in `question_list`. Older activity logs can contain private text. The core replaces
blocked and failed crew results with a generic update and keeps the timestamp for pagination.
