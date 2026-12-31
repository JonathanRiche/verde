# Companion Access to Paired Remote Hosts

Status: implemented (`companion.remote_hosts.v1`, `access.actor.v1`).

## Model

A Verde companion running on machine **A** (the origin daemon) can discover machines the user has already paired with A (**B**, the destination daemon), read from them, and delegate chats to them through Verde MCP tools, with completion, approval-needed, and blocked status flowing back into the companion's conversation and Crew.

- **No daemon-to-daemon sync.** Machine A's daemon acts as a paired client of machine B's gateway using the existing connection profiles, pinned `runtime_id` / `instance_id`, device credentials, and OS credential store (`packages/desktop/src/daemon/remote_hosts.zig` wrapping `packages/desktop/src/runtime/service.zig`). No separate companion credential or pairing step exists.
- **Companions only.** A non-local `host` argument is honored only when a daemon-minted caller token (`caller_token` argument, `X-Verde-Caller` header, or `VERDE_CALLER_TOKEN`) verifies via `caller_token.verifyAlloc` and names a current companion thread. A bare `parent_thread_id` is never proof. Ordinary agent chats, external MCP clients, and callers with missing/invalid/non-companion tokens receive `companion_caller_required` with zero network calls, zero profile/keyring access, and no `remote_tasks` row; for them `list_hosts` returns only the local machine.
- **No fallback to local.** An unknown, not-ready, offline, revoked, identity-mismatched, or disabled remote host always returns a structured MCP error (`isError: true`). A host-qualified call never falls back to running locally.
- **Destination is authoritative.** Effective access is bounded by what machine B grants machine A's device (`scopes`, `preset`, `max_access_mode`, revocation). New user-authorized pairings default to **Full** unless the user selects a narrower preset (`Chat` or `Monitor`). Existing devices retain their stored scopes on upgrade.
- **Lazy start & kill switch.** When no paired hosts exist and no active `remote_tasks` exist, A never initializes a remote service or touches the OS credential store. Setting `VERDE_REMOTE_HOSTS=0` disables remote hosts (`list_hosts` returns only local; any remote `host` fails with `remote_hosts_disabled`).

## Tool coverage

### New discovery tool

- `list_hosts` (read-only): returns this machine (`local: true`) plus each paired host's `runtime_id`, `profile_id`, `label`, `phase`, `ready`, `not_ready_reason`, `capabilities`, effective `scopes` / `preset` / `max_access_mode`, `usable_tools`, and any per-companion `host_access` restriction. Never exposes credentials, secret URLs, or SSH secrets.

### Tools accepting optional `host`

`host` accepts a canonical `runtime_id`, a `profile_id`, or a unique case-insensitive `label`. Omitting `host`, passing `""`, or passing `"local"` targets this machine and preserves local responses unchanged. Remote responses add `host: { runtime_id, label }` at the top level.

| Tool | RPC(s) on B | Required scope on B |
| --- | --- | --- |
| `list_workspaces` | `workspace.list` | `repository:read` |
| `list_chat_threads` | `chat.thread.list` | `chat:read` |
| `read_chat_thread` | `chat.thread.get` | `chat:read` |
| `open_chat` | `chat.thread.upsert` (+ `providers.status` / `provider.models.list`) | `chat:write` |
| `send_chat_message` | `chat.turn.start` (+ `chat.thread.get`; `provider.models.list` when changing effort) | `chat:write` |
| `tail_chat_turn` | `chat.turn.tail` | `chat:read` |
| `approve_chat_turn` | `chat.turn.approve` | `chat:write` |
| `stop_chat_turn` | `chat.turn.cancel` | `chat:write` |
| `list_linked_chats` | Local on A (filtered by `host`) | none |
| `clear_linked_chats` | Local on A (filtered by `host`) | none |
| `list_issues`, `read_issue` | `issue.list`, `issue.view` | `repository:read` |
| `list_schedules` | `schedule.list` | `chat:read` |

`open_chat` on B follows the same access rule as on A (see [Access](mcp-orchestration.md#access)): A decides the level from the companion's running turn and sends it along when it is supervised. B must advertise `chat.opener_access.v1`, because an older one would let that chat open others with full access; without it the call fails with `not_supported_on_host` and "Update Verde on ...". Companions with full access open chats on older hosts as before. B still holds every turn from A to this device's own limit there, and `access_mode` in the result shows the lower of the two.

Remote `send_chat_message` reads the chat's settings on B first and sends its access level along. If B can't read the chat, nothing is sent, because B would run a message without a level with full access. What a supervised companion sends without the user's yes carries `_held_to_supervised: true`: B runs it supervised, whatever level the chat has by the time it goes out. The mark can only lower what a message gets there. A asks B with `core.capabilities` before each such message, also before it sends one again. If B doesn't advertise `chat.held_supervised.v1`, nothing is sent: the call fails with `not_supported_on_host` and "Update Verde on ...", or the waiting task ends as failed with that text. It resolves the working directory on B from B's workspace/repository binding and rejects A-local `project_path` values.

### Fleet observability tools (`list_machines`, `get_usage`)

`list_machines` and `get_usage` are read-only MCP tools backed by the local daemon's `machines.overview` and `usage.overview` fleet RPCs (`fleet.overview.v1`). Their optional `host` input filters fleet results rather than forwarding a single remote tool call:

- Ordinary agents (without a verified companion `caller_token`) see only this machine (`restricted: true`).
- Verified companions see this machine plus paired hosts permitted by their `host_access` policy; machine A fans out per-host `host.metrics`, `usage.summary`, and `providers.usage` (`runtime:read`) over the shared non-blocking router lane.
- See [Machines & Usage](machines-and-usage.md) for full contract, coverage, and accounting rules.

### Tools NOT host-qualified

The following tools require the destination's desktop UI or have no paired RPC and remain local-only with unchanged schemas: `list_panes`, `close_pane`, `add_workspace_tab`, `present_chat`, `queue_chat_followup`, `get_chat_draft`, `set_chat_draft`, `create_schedule`, `update_schedule`, `delete_schedule`, `run_schedule`, all terminal surface tools, all browser tools, all process/lease tools, and `pair_runtime` / `runtime_pair_status`.

### Turn-addressed forwarding

`tail_chat_turn`, `approve_chat_turn`, `stop_chat_turn`, and the underlying daemon RPCs (`chat.turn.tail`, `chat.turn.approve`, `chat.turn.cancel`, `chat.tasks.get`) look up `turn_id` locally first and then in A's `remote_tasks` table.

- **Non-MCP daemon clients** (e.g. a user answering a Needs-you approval card on desktop/web/mobile) can forward `chat.turn.approve`, `chat.turn.cancel`, `chat.turn.tail`, and `chat.tasks.get` only for turns already recorded in `remote_tasks`.
- **MCP callers** reaching a remote turn must still present a verified companion caller token matching the companion that owns the `remote_tasks` row.
- **Approvals** follow the same rule for every agent call, including MCP `tasks/update` and the CLI run by an agent. Any other agent gets `access_denied`, as does a companion token that is not enough on its own (see `mcp-orchestration.md`), one together with the key of another chat (`X-Verde-Chat-Key`), and `approve_chat_turn` with `host` for a turn that has no `remote_tasks` row on A: B would take it for the user's own answer.
- **Stops** by an agent follow the approval rule too while the turn waits for an approval. A goes by what it last heard from B (the watcher polls every few seconds). It refuses with `access_denied` an agent without that proof when the turn waits. When A cannot tell, because `stop_chat_turn` names a `host` and a turn that has no `remote_tasks` row on A, or because A lost contact with B (`unreachable`, `lost`, `access_revoked`), it first asks B with `chat.turn.tail`: a turn that waits, or whose state A can't read, is refused, and if B can't be reached the error says that (`host_offline`, retryable) and that the chat was not stopped. A stop A lets through without the proof goes to B marked `via_agent: true`, so B refuses it if the turn began to wait in the meantime. An older B ignores the mark and stops the turn; one too old to report approvals looks as if it never waits. The user's stops are always forwarded.

## Authorization order

Every host-qualified MCP call checks, in order:

1. **Verified companion caller** (`caller_token.verifyAlloc` + current companion thread; else `companion_caller_required`).
2. **Feature enabled** (`VERDE_REMOTE_HOSTS != 0`; else `remote_hosts_disabled`).
3. **Host resolution, identity pin, and readiness** (`unknown_host`, `ambiguous_host`, `host_identity_changed`, `host_access_revoked`, `host_offline`, `host_not_ready`).
4. **Per-companion `host_access` restriction** (`all` default | `selected` | `none`, configurable via `companion.update` and conversationally via `set_scope`; narrowing applies immediately, self-widening creates a Needs-you approval card).
5. **Companion workspace scope `selected`** (requires a host-qualified grant `(runtime_id, workspace_id)` in `companion_remote_scope_workspaces` or an unconsumed `allowed_once` request; otherwise creates a Needs-you access request card and returns `companion_restricted`).
6. **Standing rules** (`companion_rules`): global rules apply everywhere; workspace/thread rules match a remote target only when scoped to that `runtime_id`. Evaluated before any network call (`rule_blocked` / `rule_applied`).
7. **Static tool-to-RPC allowlist** on A (`remote_hosts.isAllowedRpc`).
8. **Destination capability and scope enforcement** on B (A pre-checks cached scopes with a single `device.self.get` refresh on cached denial; B's gateway enforces per-RPC scopes and revocation fail-closed).

## Structured errors

Errors return MCP `isError: true` with stable `code`, plain-language `message`, and `retryable`:

- `companion_caller_required`, `remote_hosts_disabled`, `companion_restricted`
- `unknown_host`, `ambiguous_host` (includes `candidates`)
- `host_not_ready` (includes `reason`: `credential_unavailable`, `identity_verification_required`, `connecting`, `unsupported`)
- `host_offline` (`retryable: true`), `host_identity_changed`, `host_access_revoked`
- `host_permission_denied` (includes `missing_scope`), `not_supported_on_host`

## Retries, offline behavior, and durability

- **Prioritized single lane.** `remote_hosts.Router` shares one `runtime.Service` lane per origin daemon (matching machine B's gateway invariant of one active access token per paired `device_id`) and gives foreground tool calls priority over background watcher ticks via a `foreground_waiting` counter. `RuntimeRpcBusy` retries boundedly (up to 15 s) inside the router, and a stale bearer token after a gateway restart re-mints once while genuine device revocation latches `host_access_revoked`. When no remote tasks are active, the background watcher sleeps lock-free without touching the store, profiles, keyring, or network.
- **Idempotent sends.** A records a `remote_tasks` row in state `sending` before calling `chat.turn.start`. A `turn_id` the companion supplies never reaches B as it is: A sends one derived from the companion and the supplied id, and returns that one. A retry with the same id therefore stays the same turn, and naming a turn that already exists on B claims nothing. Afterwards the companion may use either id. On unknown send outcome, the watcher checks B by the sent `turn_id` and resends with it at most 3 times within 60 s before marking `failed`. Offline at send time fails fast with `host_offline` and leaves nothing queued.
- **Offline while running.** The background watcher backs off exponentially (2 s base up to 30 s). After 60 s unreachable, the task becomes `unreachable` (one Needs-you card, no delivery spam). On reconnect, state reconciles and any transition delivers once.
- **Delivery and restart recovery.** Transitions write to `remote_deliveries` and deliver through the exact same `deliverThreadPrompt` path local children use (`remote-child-event:<task_id>:<parent_thread_id>:<revision>`). Restarts resume active `remote_tasks` without duplicate deliveries.
- **Revocation & identity replacement.** Revocation on B latches `host_access_revoked`, marks open tasks `access_revoked` (one delivery each), and stops polling without deleting the user's profile. Different `runtime_id` fails with `host_identity_changed` (zero RPCs); new `instance_id` marks open tasks `lost` (one delivery each).

## Audit and destination attribution

- **On A:** Every host-qualified companion call appends a `remote` entry to `companion_log` (host label, `runtime_id`, tool, target ids, outcome, refusal reason) scrubbed with `scrubAlloc` (secrets, `vct1.` tokens, and `verde://pair` links are redacted). Refused non-companion calls log at daemon warning level. Forwarded approvals record whether the user or a companion decided.
- **On B (`access.actor.v1`):** The gateway strips any client-supplied `_gateway_actor` field and stamps `_gateway_actor: { device_id }` on every RPC it forwards. B's daemon reads the device's limit by it. When B advertises `access.actor.v1`, A may include length-bounded display-only `on_behalf_of` (`kind`, `name`, `origin_runtime_id`, `origin_label`). B records the acting `device_id` in `remote_message_actors` and display sender attribution (`"<Name> on <origin_label>"`) in `message_senders`.

## Compatibility

- All tables are additive side tables created at store open (no SQLite schema version bump, no `PROTOCOL_VERSION` bump).
- Capabilities: `companion.remote_hosts.v1` (origin) and `access.actor.v1` (destination).
- When A is paired with B as **Chat**, B treats it like any [device limited to supervised work](serve-pair-connect.md#devices-limited-to-supervised-work). A passes `answered_by: "person" | "agent"` along with an answer to a tool request, and B takes only a person's from such a device. An A on v0.1.137 or older doesn't say who answered; its answers count as a person's.
- An older A doesn't send `_held_to_supervised`. A B without `chat.held_supervised.v1` gets no message that needs it. What the user said yes to, and what a companion with full access sends, goes to every B as before.
- Against an older B lacking these capabilities, A skips `on_behalf_of` attribution and falls back from `chat.tasks.watch` to `chat.turn.tail` (`chat.turns.v1`).

## Testing

All tests are hermetic (temporary directories, stub providers, loopback/in-memory transport, memory-only credentials; never touch the user's daemon, profile store, or OS keyring):

```sh
verde lease run -- zig build daemon-test --release=safe -Dbrowser-backend=native_webview -Dtest-filter="remote hosts"
verde lease run -- VERDE_IT_SCENARIO=remote_hosts zig build headless-daemon-it --release=safe -Dbrowser-backend=native_webview
```
