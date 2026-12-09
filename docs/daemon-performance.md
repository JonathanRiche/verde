# Verde Daemon Performance Investigation & Measured Improvements

Investigation conducted on `lightning` (AMD Ryzen 7 8845HS, 8 cores / 16 threads, 28 GiB RAM, Linux 7.2.15, `/dev/nvme0n1p2` btrfs) on 2026-12-09.

> **Important distinction:** Section 1 reports **read-only live observations** from the running production `verde-daemon` on Lightning (never disturbed or restarted). Sections 2–4 report **controlled, repeatable before/after measurements** run exclusively against disposable `verde-daemon` instances and isolated SQLite stores under `/var/tmp` (same NVMe/btrfs filesystem as production for realistic `fsync` durability costs).

---

## 1. Live Production Observations on Lightning (Read-Only)

### Environment & Observed Build
- **Live binary:** `/home/volt/development/verde_workspace/verde/zig-out/bin/verde-daemon` (built `2026-12-08 20:33:39 -0500`, SHA1 BuildID `5b300a4a79edeade6e3704e9a1e75f6ed075aade`, around commit `0d6f9c7e`, uptime `22,476 s` / `6.24 h` at sampling start).
- **Database scale (`~/.local/share/verde/Native/state.sqlite`, read-only):** `518 MiB` (`126,508` 4 KiB pages, WAL `26.2 MiB`, `PRAGMA journal_mode = wal`, `PRAGMA synchronous = 2 (FULL)`).
  - `messages`: `68,194` rows (`456.23 MiB` table pages; `431.44 MiB` body text; mean `6.6 KiB`, max `2.65 MiB`). Top 3 open threads hold `50.1 MiB` (`1,226` msgs), `42.95 MiB` (`1,176` msgs), and `34.86 MiB` (`2,016` msgs).
  - `threads`: `245` rows across `5` workspaces; `client_message_keys`: `68,215` rows; `store_receipts`: `9,699` rows; `chat_turns`: `2,745` rows; `message_senders`: `142` rows; `message_replies`: `1` row; `message_reactions`: `0` rows; `workspace_aliases`: `0` rows.
- **Active concurrency at sampling time:** `35–39` daemon threads (`24` IPC workers + accept + background loops + active turn workers), `7` `agy` workers, `5` `codex` workers, `2` `opencode`, `2` `verde` CLI/MCP bridges, `3` concurrent `zig` builds, host loadavg `2.6–3.2`.

### 90-Second Live Time-Series Sample (`/proc/3984668`, 1 Hz, N=91)
| Metric | Mean | p50 | p95 | Max | Lifetime total (6.24 h) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Daemon CPU (1 core = 100%) | 3.83% | 1.00% | 14.55% | 26.00% | ~450 CPU-s |
| — user / sys split | 2.09% / 1.74% | 1.00% / 0.00% | 4.55% / 8.00% | 19.00% / 11.00% | ~45% kernel sys time |
| Daemon RSS | 144.9 MiB | 143.8 MiB | 144.2 MiB | **226.7 MiB** | HWM 234.9 MiB (+83 MiB spikes) |
| `rchar/s` (read syscalls bytes) | 4.59 MiB/s | 0.09 MiB/s | 26.87 MiB/s | **98.14 MiB/s** | **121.1 GB** |
| `syscr/s` (read syscalls/s) | 1,368 /s | 128 /s | 7,151 /s | **25,250 /s** | **31.53 million** |
| Physical disk read / write | 149 / 15 KiB/s | 0 / 0 KiB/s | 48 / 80 KiB/s | 11,623 / 308 KiB/s | 747 MiB / 2.22 GiB |
| Voluntary / nonvoluntary ctxt sw/s | 49.4 / 0.7 /s | 49.5 / 0.0 /s | 101.1 / 3.0 /s | 113.0 / 8.0 /s | 874,659 / 3,375 |

### Latency Decomposition from Production Logs (`verde.stderr.log` & `mcp-events.jsonl`, 32.2 h)
| Stage / Operation | Sample count (N) | Mean | p50 | p95 | p99 | Max | Notes / Bottleneck attribution |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| **Upstream model + spawn (`first_delta_ms`)** | 643 | 68,909 ms | 4,033 ms | 343,690 ms | 896,529 ms | 9,732,924 ms | Provider/model TTFT (external to daemon) |
| **Upstream streaming (`done - first_delta`)** | 619 | 384,683 ms | 7,072 ms | 2,435,729 ms | 6,094,452 ms | 12,909,608 ms | Model generation + tool loops (external) |
| **Daemon turn durable commit (`commit_ms`)** | 639 | 32.1 ms | 13.0 ms | 98.6 ms | **406.2 ms** | **1,240 ms** | SQLite write + `service.mutex` queue wait behind large reads |
| **GUI snapshot flush (`sched → echo`, daemon RPC)** | 12,218 | — | 19 ms | 43 ms | 120 ms | 5,247 ms | `state.snapshot.replace` (3x JSON parse + ~170 SQLite prepares + `fsync`) |
| **GUI persistence flush (`sched → ack`, incl. UI)** | 12,602 | 94.6 ms | 109 ms | 112 ms | 219 ms | 442 ms | Includes GUI ack cadence; `371` save conflicts observed |
| **MCP `read_chat_thread` (local + remote)** | 28,529 | 68.9 ms | 18.0 ms | **195.0 ms** | **226.7 ms** | **625 ms** | **40% (`11,383`) took 100–625 ms**; `2,836` returned `response_too_large` |
| **MCP `tail_chat_turn`** | 25,624 | 0.1 ms | 0.0 ms | 0.0 ms | 1.0 ms | 207 ms | In-memory fast path; 207 ms max when hitting durable fallback behind mutex |
| **MCP `send_chat_message`** | 449 | 33.2 ms | 13.0 ms | 108.0 ms | 250.4 ms | 406 ms | Turn acceptance + SQLite lock wait |
| **MCP `list_chat_threads`** | 75 | 28.6 ms | 3.0 ms | 289.8 ms | 318.8 ms | 321 ms | Blocked behind `service.mutex` during large reads |
| **MCP `list_workspaces`** | 195 | 22.1 ms | 1.0 ms | 51.0 ms | 189.9 ms | 314 ms | Blocked behind `service.mutex` during large reads |
| **MCP `report_chat_blocked`** | 52 | 82.0 ms | 36.5 ms | 256.2 ms | 409.5 ms | 536 ms | Store update + attention push |
| **MCP `open_chat`** | 131 | 544.6 ms | 63.0 ms | 1,618 ms | 2,011 ms | 2,020 ms | Includes 64 remote/auth errors + remote RPC hops |

### Root Causes Identified on Live Daemon
1. **Single exclusive `StoreService.mutex` + single `zqlite.Conn`:** Every read RPC (`chat.thread.get`, `chat.message.list`, `chat.thread.list`, `workspace.list`, `core.snapshot`, `daemon.storeStatus`) serialized against every write (`chat.turn.commit`, `state.snapshot.replace`, `chat.message.append`) AND held the mutex across JSON serialization (`okValueResponse`) and thousands of individual heap `free` calls.
2. **Oversized `chat.thread.get` discard loop:** Unbounded `read_chat_thread` polls on 20–50 MiB threads read all overflow pages under `service.mutex`, allocated 10k+ heap strings, serialized 50+ MiB of JSON (+83 MiB RSS spike), `secureZero`'d the 50+ MiB buffer, and discarded it as `response_too_large` (`> 8 MiB`).
3. **Tiny 2 MiB default SQLite page cache on a 518 MiB DB:** No `cache_size`, `temp_store`, or `mmap_size` PRAGMAs caused `1,368–25,250 pread64/s` (`121 GB` read syscalls in 6.2 h) and ~45% kernel `sys` CPU.
4. **Per-row correlated metadata subqueries & double alias lock:** Every message row executed 3 correlated subqueries (`message_senders`, `message_reactions` with co-routine + temp B-tree even when the table had 0 rows, `message_replies`) plus JSON encoding in SQLite and `std.json.parseFromSlice` in Zig. Separately, `resolveWorkspaceAliasParam` acquired `lockDaemon` + `lockStoreService` + queried SQLite on every `chat.*` request even with 0 workspace aliases.
5. **`state.snapshot.replace` overhead:** Ran 3 full JSON passes (`classifyServerRequest` tail scan + generic `std.json.Value` DOM + `parseFromValueLeaky`), heap-allocated full snapshot JSON to SHA-256 fingerprint it, re-prepared ~170 SQLite statements per flush, re-ran `replaceSnapshotMessageTail` (with an unindexed `chat_turns` scan) on every empty draft thread, and executed N×2 queries in `snapshotMessageTailAlreadyStored`.
6. **Idle background polling:** `TerminationWatcher` (25 ms / 40 Hz), `drainSessionsThread` (20 ms / 50 Hz even with 0 PTY sessions), `pushSenderThread` (200 ms / 5 Hz running 2 SQLite writes + 1 select even when outbox is empty), and `schedulerThread` (250 ms / 4 Hz querying `companion_decisions` even when empty) produced ~101 wakeups/s while completely idle.

---

## 2. Implemented Changes

All changes preserve full SQLite WAL durability (`PRAGMA synchronous = FULL` unchanged), strict mutation ordering and optimistic-concurrency receipts, and FIFO fairness:

1. **WAL Read-Only Connection Pool & Off-Lock Arena Read Serialization** (`packages/desktop/src/terminal/sessionizer.zig`, `packages/desktop/src/daemon/store.zig`):
   - Added a bounded 8-slot lazy WAL read-only connection pool (`SQLITE_OPEN_READONLY | SQLITE_OPEN_EXRESCODE`, `PRAGMA query_only = ON`) inside `StoreService` with clean drain/teardown before `store.deinit()`.
   - Routed all read RPCs (`daemon.storeStatus`, `workspace.list`, `workspace.repository.manifest.get`, `chat.thread.get`, `chat.thread.list`, `chat.message.list`, `chat.turn.record`, `surface.completion.observe`, `surface.commitProof.classify`, `core.snapshot`, `core.changes` revision read, durable `chat.turn.tail` fallback) through pooled read snapshots (`BEGIN`...`COMMIT` for multi-statement linearizability), allocating read DTOs in the per-request arena and releasing the read connection *before* `okValueResponse`.
   - Added `Store.loadWorkspaceRepositoryManifestInTransaction` to avoid nested `BEGIN` inside read snapshots.
   - Added lock-free `has_workspace_aliases` atomic fast path on `StoreService` so `resolveWorkspaceAliasParam` skips locks and SQLite when no aliases exist.
2. **Oversized `chat.thread.get` Early-Abort & Direct Metadata Joins** (`packages/desktop/src/terminal/sessionizer.zig`):
   - Added `loadThreadGetResultBounded` with an `octet_length(body)` header-only pre-check (skipping SQLite overflow pages) plus a streaming `min_wire_bytes` early-abort during row decoding before body allocation or JSON serialization.
   - Replaced per-row correlated subqueries and SQLite-JSON-encode/Zig-JSON-decode round-trips with direct `LEFT JOIN` on `message_senders`, `schedules`, and `message_replies`, plus a table-nonempty guard and per-message `exists(...)` gate on `message_reactions`.
3. **SQLite Connection Pragmas** (`packages/desktop/src/db/schema.zig`):
   - Added `configureConnectionPragmas`: `cache_size = -16384` (writer) / `-4096` (pooled readers), `temp_store = memory`, and `mmap_size = 268435456` (256 MiB read-only shared page-cache mapping), preserving `foreign_keys = on`, `journal_mode = wal`, and default `synchronous = FULL`.
4. **`state.snapshot.replace` Fast Path & Prepared Statement Reuse** (`packages/desktop/src/daemon/store.zig`, `packages/desktop/src/terminal/sessionizer.zig`):
   - Added direct single-pass typed `handleSnapshotReplaceRequest` bypassing both `classifyServerRequest` tail scanning and generic `std.json.Value` DOM materialization (with exact fallback to `handleRequest` on malformed/invalid inputs).
   - Added zero-allocation streaming `Sha256Writer` (`fingerprintValueBuf`, verified byte-for-byte identical to `encodeValue + fingerprintBytes`).
   - Reused prepared statements in `prepareSnapshotTargets` and `reconcileSnapshotThreads`, cached session temp-table creation flags, skipped `providerThreadIdForClientWrite` when `provider_thread_id` is unchanged, skipped `replaceSnapshotMessageTail` for unchanged empty draft threads, collapsed `snapshotMessageTailAlreadyStored` to a single ranged query, and filtered `replaceSnapshotMessageTail`'s `chat_turns`/`chat_rewinds` subqueries by `(workspace_id, local_thread_id)`.
5. **Idle Background Polling Reduction** (`packages/desktop/src/daemon_main.zig`, `packages/desktop/src/terminal/sessionizer.zig`):
   - Replaced `TerminationWatcher`'s 25 ms polling loop on POSIX with an async-signal-safe self-pipe + `poll()` (0 idle wakeups, instant signal response).
   - Added lock-free generation-guarded idle gates for `pushSenderThread` (`push_outbox_pending`, `push_next_due_ms`, `push_outbox_gen`) and `decisionContinuationsDue` (`decision_continuations_pending`, `decision_continuations_gen`).
   - Adapted `drainSessionsThread` sleep from 20 ms to 250 ms when no PTY sessions exist and `idle_exit_ms` is unset (preserving 20 ms cadence whenever PTYs or idle-exit timers are active).

---

## 3. Controlled Disposable-Daemon Benchmark Results (NVMe `/var/tmp`)

Reproduced with:
```bash
python3 scripts/dev/benchmark-daemon.py --binary ./zig-out/bin/verde-daemon --scale realistic --tmp-root /var/tmp
```
Deterministic seed: `70.12 MiB` SQLite DB on `/dev/nvme0n1p2` (`btrfs`, real `fsync`), `5` workspaces, `100` threads (`3` oversized ~28 MiB threads, `10` medium 200-msg threads, `82` normal threads, `5` empty drafts), `8,580` messages.

### 3.1 Idle Cost (6 s, 0 active clients)
| Metric | Baseline | After | Improvement |
| --- | ---: | ---: | ---: |
| CPU % | 0.17% | **0.00%** | eliminated |
| Voluntary context switches/s (all threads) | 100.7 /s | **10.0 /s** | **10.1x fewer** |
| Private heap (`RssAnon`) / Total RSS | 9.75 / 18.08 MiB | 9.83 / 19.28 MiB | unchanged |

### 3.2 Isolated Single-Op Micro-Profiles
| Operation | N | Baseline p50 / p95 / p99 (ms) | After p50 / p95 / p99 (ms) | `syscr/s` Base → After |
| --- | ---: | ---: | ---: | ---: |
| `status` (in-memory) | 100 | 0.03 / 0.05 / 0.08 | 0.03 / 0.06 / 0.08 | 0 → 0 |
| `daemon.storeStatus` | 100 | 0.03 / 0.06 / 0.07 | 0.04 / 0.06 / 0.07 | 0 → 0 |
| `workspace.list` | 50 | 0.26 / 0.40 / 0.45 | **0.22 / 0.34** / 0.47 | 128 → 69 |
| `chat.thread.list` (recent) | 50 | 0.98 / 1.21 / 1.25 | 0.96 / 1.19 / 1.33 | 158 → **0** |
| `core.snapshot` (composite) | 25 | 0.77 / 0.96 / 1.06 | 0.79 / 1.01 / 1.13 | 284 → **0** |
| `chat.thread.get` (bounded `last_n=40`) | 50 | 0.56 / 0.72 / 0.80 | **0.50 / 0.63 / 0.76** | 1,019 → **0** |
| `chat.thread.get` (medium 200 msgs) | 25 | 2.21 / 2.77 / 3.13 | 2.42 / 2.88 / 2.90 | 33,803 → **0** |
| **`chat.thread.get` (large >16 MiB)** | 10 | **33.13 / 38.11 / 39.98** | **0.28 / 1.08 / 1.49** | **242,928 → 0** (**118x p50**) |
| `chat.message.list` (backward 50) | 50 | 0.98 / 1.28 / 1.33 | 1.08 / 1.32 / 1.38 | 55,910 → **0** |
| `chat.message.append` (durable NVMe `fsync`) | 40 | 2.96 / 4.09 / 5.97 | 2.97 / 3.90 / 5.63 | 141 → **0** |
| **`state.snapshot.replace` (GUI flush, 593 KiB)** | 20 | **17.52 / 19.26 / 25.84** | **12.60 / 14.22 / 21.92** | **1,552 → 0** (**1.39x**) |

### 3.3 Sustained Realistic Concurrent ADE Workload (12 s, 9 concurrent actors)
1 GUI actor (`state.snapshot.replace` + `core.snapshot`), 1 `core.changes` long-poller, 4 MCP/watcher readers (including 12% oversized thread reads mirroring Lightning), 2 durable writers (`chat.message.append`), 1 control-plane probe (`daemon.storeStatus` + `status`). Zero unexpected errors in both runs.

| Metric / Class | Baseline | After | Improvement |
| --- | ---: | ---: | ---: |
| **Total throughput** | **297.6 ops/s** (N=3,575) | **2,832.5 ops/s** (N=36,717) | **9.5x higher** |
| **Daemon CPU (user / sys)** | 98.9% (66.6% / 32.3%) — 1-core cap | 219.9% (151.8% / 68.0%) — multi-core scaling | Unblocked single-lock ceiling |
| **Private heap (`RssAnon`)** | **86.86 MiB** | **40.95 MiB** | **2.1x lower private RAM** |
| **Shared file-mapped RSS (`RssFile`)** | 9.22 MiB | 181.21 MiB (shared OS page-cache mmap) | Replaces `pread64` copies |
| **`rchar/s` (read syscall bytes)** | **763.6 MiB/s** | **3.50 MiB/s** | **218x lower** |
| **`syscr/s` (read syscalls/s)** | **196,818 /s** | **895 /s** | **220x lower** |
| `probe_store_status` p50 / p95 / p99 | 18.06 / 51.79 / 62.98 ms (N=257) | **0.21 / 0.99 / 2.46 ms** (N=466) | **86x / 52x / 26x faster** |
| `write_message_append` p50 / p95 / p99 | 36.84 / 76.29 / 108.42 ms (N=266) | **3.89 / 8.09 / 15.97 ms** (N=438) | **9.5x / 9.4x / 6.8x faster** |
| `gui_snapshot_replace` p50 / p95 / max | 45.00 / 83.47 / 83.47 ms (N=14) | **17.59 / 19.84 / 19.90 ms** (N=15) | **2.6x / 4.2x / 4.2x faster** |
| `read_large_oversize` p50 / p95 / p99 | 39.20 / 77.72 / 101.64 ms (N=281) | **1.01 / 2.05 / 3.58 ms** (N=4,174) | **39x / 38x / 28x faster** |
| `read_thread_bounded` p50 / p95 / p99 | 5.91 / 46.49 / 72.18 ms (N=900) | **0.96 / 1.99 / 4.07 ms** (N=13,365) | **6.2x / 23x / 18x faster** |
| `read_message_page` p50 / p95 / p99 | 5.80 / 49.30 / 69.03 ms (N=558) | **1.20 / 2.33 / 4.37 ms** (N=7,692) | **4.8x / 21x / 16x faster** |
| `read_thread_list` p50 / p95 / p99 | 2.96 / 38.54 / 63.79 ms (N=426) | **1.31 / 2.34 / 3.97 ms** (N=5,598) | **2.3x / 16x / 16x faster** |
| `read_workspace_list` p50 / p95 / p99 | 2.56 / 41.07 / 64.36 ms (N=353) | **0.49 / 1.14 / 3.06 ms** (N=4,045) | **5.2x / 36x / 21x faster** |
| `core_changes_poll` p50 / p95 / p99 | 40.28 / 110.22 / 126.17 ms (N=273) | **9.04 / 53.17 / 57.32 ms** (N=453) | **4.5x / 2.1x / 2.2x faster** |

### 3.4 Burst Saturation, Queue Fairness & Change-Wake Decomposition
| Scenario | Baseline | After | Notes |
| --- | ---: | ---: | --- |
| **Burst (40 simultaneous + 8 parked long-polls)** | p50 29.33 / p95 38.69 / max 41.78 ms (0 err) | **p50 9.27 / p95 16.57 / max 19.98 ms** (0 err) | **3.2x p50 / 2.3x p95 faster**; all 8 parked woken cleanly |
| **Queue fairness (`daemon.storeStatus`, N=60 under 3 heavy readers + 1 writer)** | p50 3.78 / p95 5.08 / max 5.37 ms | **p50 0.21 / p95 1.47 / max 1.68 ms** | **18x p50 / 3.5x p95 faster**; zero starvation, 0 errors |
| **Change-delivery wake decomposition (N=30)** | commit p50 3.54 ms / wake p50 0.05 ms / e2e 3.67 ms | commit p50 3.50 ms / wake p50 0.06 ms / e2e 3.63 ms | Sub-0.1 ms post-commit wake preserved |

---

## 4. Verification Summary

- **Full unfiltered daemon unit/store/RPC/provider suite:** `zig build daemon-test --release=safe -Dbrowser-backend=native_webview` — **PASS (exit 0)**, including regression tests for `Store.fingerprintValueBuf` byte-for-byte digest parity, `snapshotMessageTailAlreadyStored` empty/populated/edited detection, `loadThreadGetResultBounded` `octet_length` + row-loop early-abort, concurrent WAL read-pool `workspace.list` / `manifest.get` alongside writes, queued-turn execution-start timestamps + `queued` tail visibility, and fresh-store `companions.initialize` v2 reset behavior.
- **Hermetic client ↔ session-daemon integration suite:** `zig build headless-daemon-it --release=safe -Dbrowser-backend=native_webview` — **PASS (`headless-daemon-it: ok`, exit 0)** through 100% completion after fixing pre-existing `83dfe784` queued-turn start-timestamp/visibility defects, updating the stale `headless_daemon_it_main.zig:11730` assertion to check visible queued state plus zero parallel execution/ledger rows (keeping strict non-overlap and transcript-order checks intact), and fixing the pre-existing `79a07ad1` fresh-store spurious `.companions` v2 reset journal entry (`M5ChangesBootstrapCursorNotZero`).
- **GUI dependency boundary:** `bash scripts/dev/check-gui-dependency-boundary.sh` — **PASS**.
- **Root daemon install & confirmation run:** `zig build daemon --release=safe -Dbrowser-backend=native_webview` installed `zig-out/bin/verde-daemon` (exit 0). Final NVMe benchmark on the installed `./zig-out/bin/verde-daemon` confirmed: idle `0.0%` CPU / `10.0 vctx/s`, sustained `2,712.5 ops/s` (`0` errors across `35,238` ops, `rchar 3.43 MiB/s`, `syscr 878/s`), `write_message_append` p50 `3.93 ms` / p99 `13.56 ms`, `gui_snapshot_replace` p50 `17.37 ms` / p95 `18.69 ms`, burst p50 `7.45 ms`, fairness probe p50 `0.20 ms` / p95 `1.22 ms`.
- **Live Lightning preservation:** Live `verde-daemon` (PID `3984668`) and live Verde sessions were never restarted or load-tested; all concurrent agent edits on `master` were preserved.

---

## 5. Remaining Limits & Next Opportunities

1. **NVMe `fsync` floor (`~2.9–3.5 ms` per write commit):** With `PRAGMA synchronous = FULL`, every durable write transaction commits an `fsync` to `/dev/nvme0n1p2`. This is an intentional durability guarantee; further write-throughput gains under heavy concurrent mutations would require group-commit batching inside `StoreService` rather than weakening durability.
2. **GUI-driven `state.snapshot.replace` cadence (`~12.6 ms` isolated / `12,580` flushes in 32 h):** The GUI still flushes full snapshots every 1–6 s (`skip_self_echo` batches of ~81 journal entries). Moving remaining GUI mutations to granular RPCs (`chat.draft.set`, `state.app.set`, etc.) would eliminate redundant snapshot flushes altogether.
3. **One request per Unix socket connection:** Transport workers open/close a Unix stream socket per RPC (`~30 µs` floor). Keeping one-request-per-connection preserves current transport simplicity and isolation; pipelined/persistent local connections would only matter beyond ~3,000 ops/s.
4. **Live verification pending relaunch:** Because live Verde on Lightning was intentionally not restarted, the installed `zig-out/bin/verde-daemon` will take effect after Juniper/user relaunches Verde.
