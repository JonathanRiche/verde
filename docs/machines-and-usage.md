# Machines & Usage

Status: implemented (`host.metrics.v1`, `usage.summary.v1`, `fleet.overview.v1`, `providers.usage.v1`).

Verde provides two integrated read-only observability views across Desktop, Web, Android, iOS, CLI, and MCP:

1. **Machines** — local and authorized paired host health: identity, connection state, freshness timestamp, CPU utilization, RAM used/total/available (with Linux cgroup v2 limit detection), disk free/total (Home + System volumes, never exposing raw paths), and active agent counts (`working`, `waiting`, `queued`).
2. **Usage** — provider plan limits & reset windows (`limits`), measured token usage (`tokens`), and measured costs (`cost`), filterable by machine, provider, model, and time range (`24h`, `7d`, `30d`, `all`).

## Core Honesty & Accounting Rules

- **Measured usage and plan limits are strictly separate.** Plan limits are account-wide quotas; measured usage tracks per-turn tokens and costs executed by Verde chat turns on each host. They are never summed or blended.
- **No fabricated numbers.** Unavailable hardware readings, unsupported providers, and missing costs are returned as `null` / explicit status (`unavailable`, `not_supported`, `not_signed_in`, `needs_update`, `offline`, etc.). Verde does not maintain a hardcoded price table for providers that omit costs (e.g., Codex shows tokens and `"No cost reported"`).
- **Reported vs. estimated costs stay separate.** `UsageTotals.cost` groups spend by `(basis, currency)` (`reported` vs. `estimated`) and never adds different bases or currencies together.
- **No double counting:**
  - Each host records measured runs in its own additive SQLite side ledger (`turn_usage`, `turn_usage_baseline`, `turn_usage_meta`) keyed by `(turn_id, run, model)` and stamped with `origin_runtime_id`.
  - `provider.thread.sync`, history reads, and remote thread views never write usage rows.
  - `usage.summary` counts only rows whose `origin_runtime_id` matches the serving host.
  - Fleet merge (`packages/headless/src/usage_view.zig`) collapses duplicate `runtime_id`s (e.g., duplicate profiles or self-pairing) before summing measured totals.
  - Claude's cumulative SDK totals are differenced against per-session baselines (`turn_usage_baseline`), falling back to `partial` main-loop tokens when the session was used outside Verde or lacked a baseline, and handling `/clear` counter resets safely.
  - Codex's `thread/tokenUsage/updated` uses per-turn `baseline = total - last` on the active `turnId` and ignores replayed foreign turns.
  - Context-window occupancy signals (`on_input_tokens`, ACP `usage_update.used`) never enter the ledger.
- **Shared accounts:**
  - Providers with stable account identifiers (Codex `accountId`, Claude lower-cased email + organization hashed inside the local bridge) emit a 32-hex-char domain-separated SHA-256 `account_key` (`sha256("verde.usage.account.v1\0" ++ provider ++ "\0" ++ id)`). Raw emails never leave the bridge, raw hashes are replaced by display ordinals (`claude-1`, `codex-1`) in fleet outputs, and paired `providers.usage` responses omit Claude's `account_key` so paired devices cannot test guessed emails (multi-machine Claude falls back cleanly to `shared_uncertain: true`).
  - Matching `(provider, account_key)` rows collapse to the freshest non-stale read as a whole, listing all machines where the account was seen.
  - When `account_key` is unavailable (`null`), Verde never guesses from matching percentages or reset times; rows remain per-machine and set `shared_uncertain: true` when multiple machines report the same provider.
- **Known exclusions:** agents started directly in terminals, title generation, bug-report triage, turns interrupted by a daemon crash before flushing, and activity prior to `since_ms` (UI, CLI, and MCP note that terminal sessions aren't included).

## Provider Coverage Matrix

| Provider | Plan limits & resets (`providers.usage`) | Measured tokens per turn | Cost reporting |
| --- | --- | --- | --- |
| **Claude** | Yes (5-hour, weekly, model-scoped, extra usage, `window_minutes` + pace, hashed `account_key`) | Yes (baseline-differenced per model; `partial` fallback if modified externally) | Estimated (SDK estimate, not a billing statement) |
| **Codex** | Yes (primary/secondary, extra meters, credits / spend cap, hashed `account_key`) | Yes (`thread/tokenUsage/updated` per active `turnId`, cached input separated) | Not reported (`unavailable`) |
| **OpenCode** | No (`not_supported` — experimental API not read) | Yes (`session.next.step.ended` incl. child sessions, deduped by message + event id) | Estimated |
| **Pi** | No (`not_supported` — session totals only) | Yes (assistant `message_end.message.usage`) | Estimated |
| **Antigravity** | Yes (`agy usage --json` buckets + tier; `account_key` unavailable) | Unavailable until ACP fixture verified | Unavailable |
| **FX** | Yes (`fx usage --json` + `fx credits --json`: AI Gateway, ChatGPT plan via FX, Grok) | Unavailable until ACP fixture verified | Unavailable |
| **Grok Build** | Plan tier only (no turn-free quota windows) | Unavailable | Unavailable |
| **Muse** | `not_supported` until `muse usage --json` fixture verified | Unavailable until fixture verified | Unavailable |
| **Cursor** | No (`not_supported`) | Unavailable (ACP server returns `{stopReason}` only) | Unavailable |
| **Custom ACP** | No (`not_supported`) | Unavailable | Unavailable |

## JSON-RPC Contract & Permissions

### Per-host methods (paired, scope `runtime:read`, read-only on limited devices)

| Method | Capability | Cache TTL | Per-host deadline | Notes |
| --- | --- | --- | --- | --- |
| `host.metrics` | `host.metrics.v1` (base, storeless) | 5 s | 3 s | Local CPU, RAM, disks, active agent counts. Never aggregates other hosts. |
| `usage.summary` | `usage.summary.v1` (store-backed) | 30 s | 4 s | Local measured tokens/costs for `range` (`24h\|7d\|30d\|all`), optional `provider`, `model`, `tz_offset_min`. |
| `providers.usage` | `providers.usage.v1` (base, storeless) | 60 s | 8 s (`wait_ms: 6000`) | Local turn-free plan limits. Additive `wait_ms` and `account_key` (`elapsed_percent` and `pace` are computed during fleet/client merge in `usage_view.zig`). Forced refresh has a 10 s cooldown. |

### Fleet methods (local owner only — NOT in `PAIRED_RPC_METHODS`)

- `machines.overview` and `usage.overview` (`fleet.overview.v1`): run only on the local daemon for Desktop, Web owner sessions, CLI, and MCP. Paired devices (phones, paired browsers, peer hosts) are refused fail-closed so a paired host can never enumerate or query other hosts through this computer.
- Mobile apps (`libverde_client`) query each connected host directly via `host.metrics`, `usage.summary`, and `providers.usage`, then merge off the main thread using `vc_render_query` (`"utility": "insights_merge"`), sharing the exact `packages/headless/src/usage_view.zig` merge and pace engine.
- Caller visibility on fleet methods matches `remote.hosts.list`:
  - **Human / owner** (desktop app, terminal CLI, web owner): local + all paired hosts.
  - **Companion with verified `caller_token`**: local + paired hosts allowed by its `HostAccessPolicy`.
  - **Ordinary agent (CLI/MCP)**: local machine only (`restricted: true`).
  - **`VERDE_REMOTE_HOSTS=0`**: local machine only; zero profile, keyring, or network access.

### Host States

| State | Meaning |
| --- | --- |
| `ok` | Fresh reading available |
| `connecting` | Connection or handshake in progress |
| `offline` | Unreachable / network or tunnel failure (retains `last_ok_ms`) |
| `unresponsive` | Connected, missed per-host deadline (retains stale values with timestamp if cached) |
| `access_revoked` | Device credential revoked; pair again |
| `identity_changed` | Runtime identity pin mismatch; review pairing |
| `no_permission` | Pairing lacks `runtime:read` |
| `needs_update` | Host lacks the required capability (`core.capabilities` check) |
| `needs_app` | SSH admin-token profile that connects only from the desktop app |

## Pace Calculation

For any limit window with `used_percent`, `resets_at_ms`, and `window_minutes <= 10080` (7 days):

- `elapsed% = clamp(100 * (now - (resets_at - window)) / window, 0, 100)`
- `delta = used% - elapsed%`
- Reset time passed -> `reset_due` (old % is not presented as current)
- `elapsed% < 2%` -> `just_started`
- `|delta| <= 5%` -> `on_pace`
- `delta > 5%` -> `ahead` (optional projected exhaustion time if before reset)
- `delta < -5%` -> `under`
- Windows longer than 7 days or missing reset/window metadata omit pace.

## CLI Reference

```bash
verde machines [list]       [--host <name|id>]... [--refresh] [--json]
verde machines show <host>  [--refresh] [--json]
verde usage [limits]        [--host <name|id>]... [--provider <name>] [--refresh] [--json]
verde usage tokens          [--host <name|id>]... [--provider <name>] [--model <id>] [--range 24h|7d|30d|all] [--refresh] [--json]
verde usage cost            [--host <name|id>]... [--provider <name>] [--model <id>] [--range 24h|7d|30d|all] [--refresh] [--json]
```

- Exit `0` when the local daemon answers (even if individual paired hosts are offline/stale/older); exit `2` on invalid arguments or unknown/ambiguous `--host`; exit `3`/`4` on daemon transport/protocol errors.
- Transport timeout is 15 s (CLI and MCP request `wait_ms: 8000`; daemon RPC default `wait_ms` is `0` for instant cached paints).

## MCP Tools

Both tools are read-only (`readOnlyHint: true`), never expose secrets or transcript contents, and apply the daemon's caller visibility rules:

- `list_machines({ host?, refresh?, caller_token? })`: compact host health, hardware metrics, active agent counts, and fleet coverage (`hosts_total`, `hosts_ok`, `hosts_unavailable`).
- `get_usage({ view?: "limits"|"tokens"|"cost", range?, provider?, model?, host?, refresh?, caller_token? })`: compact usage summary with limits sorted by least remaining % (capped at 20), models capped at 10, series omitted, plus explicit `coverage` and honesty `notes`.
