#!/usr/bin/env python3
"""Reproducible disposable-daemon benchmark suite for verde-daemon.

Spawns an isolated `verde-daemon` in a temporary data directory (never touching
live user data or sockets), seeds a deterministic ADE-scale SQLite database, and
measures:
  1. Idle cost (CPU, RSS, context switches, read/write syscalls)
  2. Single-operation latency profiles (microbenchmarks across read/write RPCs)
  3. Sustained realistic concurrent ADE workload (mixed GUI + MCP + writers + probes)
  4. Bursty saturation & queue fairness (worker-pool/accept-queue burst + FIFO fairness)
  5. Change-delivery wake latency decomposition (persistence vs wake delivery)

Usage:
  python3 scripts/dev/benchmark-daemon.py --binary ./zig-out/bin/verde-daemon --out baseline.json
"""

import argparse
import concurrent.futures
import hashlib
import json
import math
import os
import random
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
from collections import Counter, defaultdict

CLK_TCK = os.sysconf(os.sysconf_names["SC_CLK_TCK"])


def pct(vals, p):
    if not vals:
        return 0.0
    s = sorted(vals)
    k = (len(s) - 1) * p / 100.0
    f = math.floor(k)
    c = min(f + 1, len(s) - 1)
    return s[f] + (s[c] - s[f]) * (k - f)


def summarize_latencies(vals):
    if not vals:
        return {"n": 0, "mean_ms": 0.0, "p50_ms": 0.0, "p95_ms": 0.0, "p99_ms": 0.0, "max_ms": 0.0}
    return {
        "n": len(vals),
        "mean_ms": round(sum(vals) / len(vals), 3),
        "p50_ms": round(pct(vals, 50), 3),
        "p95_ms": round(pct(vals, 95), 3),
        "p99_ms": round(pct(vals, 99), 3),
        "max_ms": round(max(vals), 3),
    }


def read_proc_snapshot(pid):
    with open(f"/proc/{pid}/stat", "r") as f:
        s = f.read()
    rparen = s.rfind(")")
    rest = s[rparen + 2 :].split()
    st = {
        "utime_ticks": int(rest[11]),
        "stime_ticks": int(rest[12]),
        "num_threads": int(rest[17]),
    }
    status = {}
    with open(f"/proc/{pid}/status", "r") as f:
        for line in f:
            k, _, v = line.partition(":")
            if k in ("VmRSS", "VmHWM", "RssAnon", "RssFile"):
                status[k] = int(v.strip().split()[0])
    vctx_total = 0
    nvctx_total = 0
    task_dir = f"/proc/{pid}/task"
    try:
        tids = os.listdir(task_dir)
    except OSError:
        tids = []
    for tid in tids:
        try:
            with open(f"{task_dir}/{tid}/status", "r") as tf:
                for line in tf:
                    if line.startswith("voluntary_ctxt_switches:"):
                        vctx_total += int(line.split()[1])
                    elif line.startswith("nonvoluntary_ctxt_switches:"):
                        nvctx_total += int(line.split()[1])
        except OSError:
            pass
    status["voluntary_ctxt_switches"] = vctx_total
    status["nonvoluntary_ctxt_switches"] = nvctx_total
    io_stats = {}
    with open(f"/proc/{pid}/io", "r") as f:
        for line in f:
            k, _, v = line.partition(":")
            if k and v:
                io_stats[k.strip()] = int(v.strip())
    return {"ts": time.monotonic(), "stat": st, "status": status, "io": io_stats}


def diff_proc(a, b):
    dt = max(b["ts"] - a["ts"], 1e-6)
    du = (b["stat"]["utime_ticks"] - a["stat"]["utime_ticks"]) / CLK_TCK
    ds = (b["stat"]["stime_ticks"] - a["stat"]["stime_ticks"]) / CLK_TCK
    return {
        "duration_s": round(dt, 3),
        "cpu_pct": round(100.0 * (du + ds) / dt, 2),
        "user_cpu_pct": round(100.0 * du / dt, 2),
        "sys_cpu_pct": round(100.0 * ds / dt, 2),
        "rss_end_mib": round(b["status"].get("VmRSS", 0) / 1024.0, 2),
        "rss_anon_mib": round(b["status"].get("RssAnon", 0) / 1024.0, 2),
        "rss_file_mib": round(b["status"].get("RssFile", 0) / 1024.0, 2),
        "hwm_mib": round(b["status"].get("VmHWM", 0) / 1024.0, 2),
        "threads": b["stat"]["num_threads"],
        "rchar_mib_s": round((b["io"]["rchar"] - a["io"]["rchar"]) / dt / (1024 * 1024), 3),
        "wchar_mib_s": round((b["io"]["wchar"] - a["io"]["wchar"]) / dt / (1024 * 1024), 3),
        "syscr_s": round((b["io"]["syscr"] - a["io"]["syscr"]) / dt, 1),
        "syscw_s": round((b["io"]["syscw"] - a["io"]["syscw"]) / dt, 1),
        "read_kib_s": round((b["io"]["read_bytes"] - a["io"]["read_bytes"]) / dt / 1024.0, 2),
        "write_kib_s": round((b["io"]["write_bytes"] - a["io"]["write_bytes"]) / dt / 1024.0, 2),
        "vctx_s": round((b["status"]["voluntary_ctxt_switches"] - a["status"]["voluntary_ctxt_switches"]) / dt, 1),
        "nvctx_s": round((b["status"]["nonvoluntary_ctxt_switches"] - a["status"]["nonvoluntary_ctxt_switches"]) / dt, 1),
    }


def rpc_call_raw(sock_path, payload, timeout_s=15.0):
    """Low-GIL raw RPC call (checks error field without full JSON DOM parse on large replies)."""
    t0 = time.monotonic()
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout_s)
    try:
        s.connect(sock_path)
        s.sendall(payload)
        chunks = []
        while True:
            buf = s.recv(262144)
            if not buf:
                break
            chunks.append(buf)
            if b"\n" in buf:
                break
        dt_ms = (time.monotonic() - t0) * 1000.0
        raw = b"".join(chunks).split(b"\n", 1)[0]
        if not raw:
            return dt_ms, "empty_response"
        if b'"error":' in raw[:512]:
            resp = json.loads(raw)
            err = resp.get("error")
            if err:
                code = err.get("code", "error")
                data = err.get("data") or {}
                reason = data.get("reason")
                return dt_ms, f"{code}:{reason}" if reason else str(code)
        return dt_ms, None
    except Exception as e:
        dt_ms = (time.monotonic() - t0) * 1000.0
        return dt_ms, type(e).__name__
    finally:
        s.close()


def rpc_call(sock_path, method, params=None, req_id=1, timeout_s=15.0):
    payload = json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params if params is not None else {}}).encode("utf-8") + b"\n"
    t0 = time.monotonic()
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout_s)
    try:
        s.connect(sock_path)
        s.sendall(payload)
        chunks = []
        while True:
            buf = s.recv(262144)
            if not buf:
                break
            chunks.append(buf)
            if b"\n" in buf:
                break
        dt_ms = (time.monotonic() - t0) * 1000.0
        raw = b"".join(chunks).split(b"\n", 1)[0]
        if not raw:
            return None, dt_ms, "empty_response"
        resp = json.loads(raw)
        err = resp.get("error")
        if err:
            code = err.get("code", "error")
            data = err.get("data") or {}
            reason = data.get("reason")
            return resp, dt_ms, f"{code}:{reason}" if reason else str(code)
        return resp, dt_ms, None
    except Exception as e:
        dt_ms = (time.monotonic() - t0) * 1000.0
        return None, dt_ms, type(e).__name__
    finally:
        s.close()


def seed_database(db_path, scale):
    rng = random.Random(42)
    con = sqlite3.connect(db_path)
    cur = con.cursor()
    cur.execute("PRAGMA journal_mode=WAL")
    cur.execute("PRAGMA synchronous=OFF")

    if scale == "quick":
        num_workspaces = 3
        large_threads = 2
        large_msgs = 700
        large_body_bytes = 30000  # ~21 MiB each
        med_threads = 6
        med_msgs = 120
        norm_threads = 30
        norm_msgs = 25
        empty_threads = 3
    else:  # realistic (~140 MiB, mirrors Lightning bimodal ADE distribution)
        num_workspaces = 5
        large_threads = 3
        large_msgs = 1100
        large_body_bytes = 26000  # ~28.6 MiB each -> exceeds 16 MiB transport limit
        med_threads = 10
        med_msgs = 200
        norm_threads = 82
        norm_msgs = 40
        empty_threads = 5

    # Ensure app_state exists & bump store_revision without wiping runtime_id/instance_id
    cur.execute("INSERT OR REPLACE INTO app_state (id, selected_workspace_index, sidebar_collapsed) VALUES (1, 0, 0)")
    cur.execute("UPDATE store_state SET store_revision = 100 WHERE id = 1")

    ws_ids = [f"ws-bench-{i}" for i in range(num_workspaces)]
    ws_row_ids = []
    for i, wid in enumerate(ws_ids):
        cur.execute(
            "INSERT INTO workspaces (workspace_id, sort_index, label, path, archived, unread_count, collapsed, thread_list_expanded, selected_thread_index) "
            "VALUES (?, ?, ?, ?, 0, 0, 0, 1, 0)",
            (wid, i, f"Workspace {i}", f"/tmp/bench-ws-{i}"),
        )
        ws_row_ids.append(cur.lastrowid)

    filler_block = ("The quick brown fox jumps over the lazy dog. Function trace and tool output line with structured JSON metadata. " * 20)
    def make_body(target_len, tag):
        repeats = max(1, target_len // len(filler_block))
        return f"[{tag}] " + (filler_block * repeats)[:target_len]

    now_ms = int(time.time() * 1000)
    thread_meta = {"large": [], "medium": [], "normal": [], "empty": [], "all_open": []}
    next_sort = [0] * num_workspaces
    msg_rows = []
    key_rows = []
    turn_rows = []
    desc_rows = []
    sender_rows = []

    def add_thread(kind, idx, ws_idx, is_open, n_msgs, body_len):
        tid = f"bench-{kind}-{idx:03d}"
        wid = ws_ids[ws_idx]
        w_rowid = ws_row_ids[ws_idx]
        s_idx = next_sort[ws_idx]
        next_sort[ws_idx] += 1
        last_act = now_ms - rng.randint(1000, 86400_000)
        cur.execute(
            "INSERT INTO threads (workspace_id, sort_index, title, archived, committed, local_thread_id, last_activity_at, provider, harness, draft, open, message_extent) "
            "VALUES (?, ?, ?, 0, 1, ?, ?, 0, 0, '', ?, ?)",
            (w_rowid, s_idx, f"Bench {kind} thread {idx}", tid, last_act, 1 if is_open else 0, n_msgs),
        )
        t_rowid = cur.lastrowid
        thread_meta[kind].append((wid, tid, t_rowid, n_msgs))
        if is_open:
            thread_meta["all_open"].append((wid, tid, t_rowid, n_msgs))
        if idx % 2 == 0:
            desc_rows.append((wid, tid, f"Description for {kind} thread {idx} covering daemon performance workload", now_ms))

        for m in range(n_msgs):
            role = 0 if (m % 5 == 0) else (2 if (m % 5 in (1, 2, 3)) else 1)
            author = "You" if role == 0 else ("Tool" if role == 2 else "Assistant")
            mid = f"msg-{tid}-{m:05d}"
            b = make_body(body_len if role == 2 else min(body_len, 1800), f"{tid}:{m}")
            ts = last_act - (n_msgs - m) * 1000
            msg_rows.append((t_rowid, m, role, author, b, mid, ts, ts))
            fp = "sha256:" + hashlib.sha256(f"{mid}:{m}".encode()).hexdigest()
            key_rows.append((t_rowid, mid, fp, m, 100))
            if role == 0 and m < 2:
                sender_rows.append((mid, wid, tid, "companion", "cmp-bench", "BenchBot", ts, ""))
        if n_msgs > 0:
            for k in range(min(4, max(1, n_msgs // 100))):
                turn_rows.append((
                    f"turn-{tid}-{k}", wid, tid, "completed", last_act - 5000, last_act - 1000,
                    "codex", 100, f"msg-{tid}-00000"
                ))

    for i in range(large_threads):
        add_thread("large", i, i % num_workspaces, True, large_msgs, large_body_bytes)
    for i in range(med_threads):
        add_thread("medium", i, i % num_workspaces, True, med_msgs, 4500)
    for i in range(norm_threads):
        is_open = i < 22
        add_thread("normal", i, i % num_workspaces, is_open, norm_msgs, 2400)
    for i in range(empty_threads):
        add_thread("empty", i, i % num_workspaces, True, 0, 0)

    cur.executemany(
        "INSERT INTO messages (thread_id, sort_index, role, author, body, message_id, created_at_ms, updated_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        msg_rows,
    )
    cur.executemany(
        "INSERT INTO client_message_keys (thread_id, message_id, message_fingerprint, sort_index, store_revision) VALUES (?, ?, ?, ?, ?)",
        key_rows,
    )
    cur.executemany(
        "INSERT INTO chat_turns (turn_id, workspace_id, local_thread_id, status, started_at_ms, finished_at_ms, provider, committed_store_revision, user_message_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        turn_rows,
    )
    cur.executemany(
        "INSERT OR REPLACE INTO thread_descriptions (workspace_id, local_thread_id, description, updated_at_ms) VALUES (?, ?, ?, ?)",
        desc_rows,
    )
    cur.executemany(
        "INSERT OR IGNORE INTO message_senders (message_id, workspace_id, thread_id, kind, companion_id, name, created_at_ms, schedule_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        sender_rows,
    )
    con.commit()
    cur.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    con.close()
    db_mb = round(os.path.getsize(db_path) / (1024 * 1024), 2)
    return {
        "db_mb": db_mb,
        "workspaces": ws_ids,
        "threads": thread_meta,
        "total_messages": len(msg_rows),
        "total_threads": large_threads + med_threads + norm_threads + empty_threads,
    }


def start_daemon(binary, data_dir):
    env = os.environ.copy()
    env.pop("VERDE_SESSIONIZER_SOCKET", None)
    env.pop("VERDE_SESSION_DAEMON_IDLE_EXIT_MS", None)

    init_res = subprocess.run([binary, "init", "--data-dir", data_dir, "--json"], env=env, capture_output=True, text=True)
    if init_res.returncode != 0:
        raise RuntimeError(f"verde-daemon init failed: {init_res.stderr}")
    return env


def launch_serve(binary, data_dir, env):
    log_path = os.path.join(data_dir, "daemon.stderr.log")
    log_f = open(log_path, "wb")
    proc = subprocess.Popen(
        [binary, "serve", "--data-dir", data_dir],
        env=env,
        stdout=log_f,
        stderr=log_f,
    )
    sock_path = os.path.join(data_dir, "verde-sessionizer.sock")
    deadline = time.monotonic() + 15.0
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            log_f.close()
            with open(log_path, "r", errors="replace") as ef:
                err_txt = ef.read().strip()
            raise RuntimeError(f"verde-daemon exited early with code {proc.returncode}: {err_txt}")
        if os.path.exists(sock_path):
            resp, _, err = rpc_call(sock_path, "daemon.storeStatus", {})
            if err is None and resp and "result" in resp:
                return proc, sock_path, log_f
        time.sleep(0.05)
    proc.kill()
    log_f.close()
    raise RuntimeError("Timed out waiting for disposable verde-daemon socket")


def build_realistic_snapshot_template(sock_path):
    resp, _, err = rpc_call(sock_path, "core.snapshot", {"scopes": ["store"]})
    if err:
        raise RuntimeError(f"core.snapshot failed: {err}")
    snap = resp["result"]["snapshot"]
    rev = resp["result"]["store_revision"]
    # Hydrate recent 25-message tails on 3 open threads to mirror real GUI snapshot payloads
    hydrated = 0
    for ws in snap.get("workspaces", []):
        for th in ws.get("threads", []):
            if hydrated >= 3:
                break
            off = th.get("message_offset", 0)
            if off >= 25:
                r, _, e = rpc_call(sock_path, "chat.message.list", {
                    "workspace_id": ws["workspace_id"],
                    "local_thread_id": th["local_thread_id"],
                    "direction": "backward",
                    "limit": 25,
                })
                if e is None and r and "result" in r:
                    msgs = r["result"].get("messages", [])
                    if msgs:
                        th["message_offset"] = msgs[0]["sort_index"]
                        th["messages"] = msgs
                        hydrated += 1
    return snap, rev


def run_benchmark(args):
    binary = os.path.abspath(args.binary)
    os.makedirs(args.tmp_root, exist_ok=True)
    tmp_dir = tempfile.mkdtemp(prefix="verde-daemon-bench-", dir=args.tmp_root)
    proc = None
    log_f = None
    results = {
        "binary": binary,
        "scale": args.scale,
        "tmp_root": args.tmp_root,
        "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    }
    try:
        env = start_daemon(binary, tmp_dir)
        db_path = os.path.join(tmp_dir, "state.sqlite")
        seed_info = seed_database(db_path, args.scale)
        results["seed"] = {
            "db_mb": seed_info["db_mb"],
            "total_threads": seed_info["total_threads"],
            "total_messages": seed_info["total_messages"],
            "workspaces": len(seed_info["workspaces"]),
        }
        print(f"[seed] DB={seed_info['db_mb']} MiB, threads={seed_info['total_threads']}, messages={seed_info['total_messages']}", flush=True)

        proc, sock_path, log_f = launch_serve(binary, tmp_dir, env)
        pid = proc.pid

        # Register benchmark client
        reg_resp, _, reg_err = rpc_call(sock_path, "daemon.client.register", {"label": "bench"})
        if reg_err:
            raise RuntimeError(f"client.register failed: {reg_err}")
        client_id = reg_resp["result"]["client_id"]

        # Warmup one light call
        rpc_call(sock_path, "daemon.storeStatus", {})

        # ------------------------------------------------------------------
        # Scenario 1: Idle cost
        # ------------------------------------------------------------------
        print(f"[1/5] Idle cost ({args.idle_s}s)...", flush=True)
        time.sleep(1.0)
        p0 = read_proc_snapshot(pid)
        time.sleep(args.idle_s)
        p1 = read_proc_snapshot(pid)
        results["idle"] = diff_proc(p0, p1)
        print(f"      CPU={results['idle']['cpu_pct']}% (u={results['idle']['user_cpu_pct']} s={results['idle']['sys_cpu_pct']}), "
              f"RSS={results['idle']['rss_end_mib']}MiB, vctx/s={results['idle']['vctx_s']}, syscr/s={results['idle']['syscr_s']}", flush=True)

        # ------------------------------------------------------------------
        # Scenario 2: Single-op micro-profiles
        # ------------------------------------------------------------------
        print("[2/5] Single-op latency profiles...", flush=True)
        large_ws, large_tid, _, _ = seed_info["threads"]["large"][0]
        med_ws, med_tid, _, _ = seed_info["threads"]["medium"][0]
        norm_ws, norm_tid, _, _ = seed_info["threads"]["normal"][0]
        ws0 = seed_info["workspaces"][0]

        micro = {}
        def bench_op(name, n, fn, expect_error=None):
            lats = []
            errs = Counter()
            p_a = read_proc_snapshot(pid)
            for i in range(n):
                _, dt, err = fn(i)
                if err != expect_error:
                    errs[err or "unexpected_ok"] += 1
                lats.append(dt)
            p_b = read_proc_snapshot(pid)
            s = summarize_latencies(lats)
            s["errors"] = dict(errs)
            s["proc"] = diff_proc(p_a, p_b)
            micro[name] = s
            print(f"      {name:<36} N={s['n']:3d} p50={s['p50_ms']:7.2f}ms p95={s['p95_ms']:7.2f}ms p99={s['p99_ms']:7.2f}ms max={s['max_ms']:7.2f}ms syscr/s={s['proc']['syscr_s']:7.0f}", flush=True)

        bench_op("status (in-memory)", 100, lambda i: rpc_call(sock_path, "status", {}, i))
        bench_op("daemon.storeStatus", 100, lambda i: rpc_call(sock_path, "daemon.storeStatus", {}, i))
        bench_op("workspace.list", 50, lambda i: rpc_call(sock_path, "workspace.list", {}, i))
        bench_op("chat.thread.list (recent)", 50, lambda i: rpc_call(sock_path, "chat.thread.list", {"recent_first": True, "limit": 50}, i))
        bench_op("core.snapshot (composite)", 25, lambda i: rpc_call(sock_path, "core.snapshot", {"scopes": ["store", "registry", "sessions", "turns"]}, i))
        bench_op("chat.thread.get (bounded last_n=40)", 50, lambda i: rpc_call(sock_path, "chat.thread.get", {"workspace_id": large_ws, "local_thread_id": large_tid, "last_n": 40, "include_tools": False, "max_body_bytes": 4096}, i))
        bench_op("chat.thread.get (medium 200 msgs)", 25, lambda i: rpc_call(sock_path, "chat.thread.get", {"workspace_id": med_ws, "local_thread_id": med_tid}, i))
        bench_op("chat.thread.get (large >16MiB)", 10, lambda i: rpc_call(sock_path, "chat.thread.get", {"workspace_id": large_ws, "local_thread_id": large_tid}, i), expect_error="response_too_large")
        bench_op("chat.message.list (backward 50)", 50, lambda i: rpc_call(sock_path, "chat.message.list", {"workspace_id": large_ws, "local_thread_id": large_tid, "direction": "backward", "limit": 50}, i))
        bench_op("chat.message.append (durable)", 40, lambda i: rpc_call(sock_path, "chat.message.append", {
            "mutation": {"request_key": f"micro-append-{i}", "client_id": client_id},
            "workspace_id": norm_ws,
            "thread_id": norm_tid,
            "message": {"message_id": f"micro-msg-{i}", "role": "assistant", "author": "Assistant", "body": f"Benchmark appended message #{i} " + ("x" * 256)},
        }, i))

        # Snapshot replace (realistic GUI flush with 3 hydrated 25-msg tails + exact revision)
        snap_template, snap_rev = build_realistic_snapshot_template(sock_path)
        def do_snap_replace(i):
            nonlocal snap_rev
            snap_copy = dict(snap_template)
            snap_copy["store_revision"] = snap_rev
            req = {
                "mutation": {
                    "request_key": f"snap-micro-{i}",
                    "client_id": client_id,
                    "expected_store_revision": snap_rev,
                },
                "snapshot": snap_copy,
                "bootstrap": False,
            }
            resp, dt, err = rpc_call(sock_path, "state.snapshot.replace", req, i)
            if err is None and resp and "result" in resp:
                snap_rev = resp["result"]["store_revision"]
            return resp, dt, err
        bench_op("state.snapshot.replace (GUI flush)", 20, do_snap_replace)
        results["micro"] = micro

        # ------------------------------------------------------------------
        # Scenario 3: Sustained Realistic Concurrent ADE Workload
        # ------------------------------------------------------------------
        print(f"[3/5] Sustained realistic concurrent ADE workload ({args.sustained_s}s)...", flush=True)
        stop_ev = threading.Event()
        sustained_lats = defaultdict(list)
        sustained_errs = defaultdict(Counter)
        lock = threading.Lock()
        all_large = seed_info["threads"]["large"]
        all_med = seed_info["threads"]["medium"]
        all_norm = seed_info["threads"]["normal"]

        def record(cat, dt_ms, err, expected_err=None):
            with lock:
                sustained_lats[cat].append(dt_ms)
                if err != expected_err:
                    sustained_errs[cat][err or "unexpected_ok"] += 1

        # Seed cursor for core.changes poller
        ch_init, _, _ = rpc_call(sock_path, "core.changes", {"wait_ms": 0})
        start_cursor = ch_init["result"]["next_cursor"] if (ch_init and "result" in ch_init) else 0

        def gui_actor():
            i = 0
            while not stop_ev.is_set():
                st_r, _, st_e = rpc_call(sock_path, "daemon.storeStatus", {}, i)
                cur_rev = st_r["result"]["store_revision"] if (st_e is None and st_r and "result" in st_r) else snap_rev
                snap_copy = dict(snap_template)
                snap_copy["store_revision"] = cur_rev
                req = {
                    "mutation": {
                        "request_key": f"sust-snap-{i}",
                        "client_id": client_id,
                        "expected_store_revision": cur_rev,
                    },
                    "snapshot": snap_copy,
                    "bootstrap": False,
                }
                _, dt, err = rpc_call(sock_path, "state.snapshot.replace", req, i)
                # Conflict is legitimate optimistic concurrency when a writer committed between status and replace
                record("gui_snapshot_replace", dt, None if err == "conflict" else err)
                i += 1
                if i % 3 == 0:
                    _, dt2, err2 = rpc_call(sock_path, "core.snapshot", {"scopes": ["store", "registry", "sessions", "turns"]}, i)
                    record("gui_core_snapshot", dt2, err2)
                stop_ev.wait(0.8)

        def changes_poller():
            cursor = start_cursor
            i = 0
            while not stop_ev.is_set():
                resp, dt, err = rpc_call(sock_path, "core.changes", {"cursor": cursor, "wait_ms": 1000}, i)
                if err is None and resp and "result" in resp:
                    cursor = resp["result"]["next_cursor"]
                record("core_changes_poll", dt, err)
                i += 1

        def mcp_reader(worker_id):
            rng = random.Random(1000 + worker_id)
            i = 0
            while not stop_ev.is_set():
                r = rng.random()
                if r < 0.12:
                    # Unbounded large thread read (mirrors watch.py / MCP fallback)
                    w, t, _, _ = rng.choice(all_large)
                    _, dt, err = rpc_call(sock_path, "chat.thread.get", {"workspace_id": w, "local_thread_id": t}, i)
                    record("read_large_oversize", dt, err, expected_err="response_too_large")
                elif r < 0.50:
                    w, t, _, _ = rng.choice(all_large)
                    _, dt, err = rpc_call(sock_path, "chat.thread.get", {"workspace_id": w, "local_thread_id": t, "last_n": 40, "include_tools": False, "max_body_bytes": 4096}, i)
                    record("read_thread_bounded", dt, err)
                elif r < 0.72:
                    w, t, _, _ = rng.choice(all_med)
                    _, dt, err = rpc_call(sock_path, "chat.message.list", {"workspace_id": w, "local_thread_id": t, "direction": "backward", "limit": 50}, i)
                    record("read_message_page", dt, err)
                elif r < 0.88:
                    _, dt, err = rpc_call(sock_path, "chat.thread.list", {"recent_first": True, "limit": 50}, i)
                    record("read_thread_list", dt, err)
                else:
                    _, dt, err = rpc_call(sock_path, "workspace.list", {}, i)
                    record("read_workspace_list", dt, err)
                i += 1

        def writer_actor(worker_id):
            rng = random.Random(2000 + worker_id)
            i = 0
            while not stop_ev.is_set():
                w, t, _, _ = rng.choice(all_norm[:10])
                _, dt, err = rpc_call(sock_path, "chat.message.append", {
                    "mutation": {"request_key": f"sust-w{worker_id}-{i}", "client_id": client_id},
                    "workspace_id": w,
                    "thread_id": t,
                    "message": {"message_id": f"sust-m-{worker_id}-{i}", "role": "assistant", "author": "Assistant", "body": f"Sustained turn message w{worker_id} #{i} " + ("a" * 512)},
                }, i)
                record("write_message_append", dt, err)
                i += 1
                stop_ev.wait(0.05)

        def probe_actor():
            i = 0
            while not stop_ev.is_set():
                _, dt, err = rpc_call(sock_path, "daemon.storeStatus", {}, i)
                record("probe_store_status", dt, err)
                _, dt2, err2 = rpc_call(sock_path, "status", {}, i)
                record("probe_status_mem", dt2, err2)
                i += 1
                stop_ev.wait(0.025)

        p0 = read_proc_snapshot(pid)
        t_s0 = time.monotonic()
        threads = [
            threading.Thread(target=gui_actor),
            threading.Thread(target=changes_poller),
            threading.Thread(target=probe_actor),
        ]
        for w in range(4):
            threads.append(threading.Thread(target=mcp_reader, args=(w,)))
        for w in range(2):
            threads.append(threading.Thread(target=writer_actor, args=(w,)))
        for th in threads:
            th.start()
        time.sleep(args.sustained_s)
        stop_ev.set()
        for th in threads:
            th.join()
        t_s1 = time.monotonic()
        p1 = read_proc_snapshot(pid)
        sust_proc = diff_proc(p0, p1)
        sust_ops = {}
        total_ops = 0
        for cat in sorted(sustained_lats.keys()):
            s = summarize_latencies(sustained_lats[cat])
            s["ops_s"] = round(s["n"] / max(t_s1 - t_s0, 1e-6), 2)
            s["errors"] = dict(sustained_errs[cat])
            sust_ops[cat] = s
            total_ops += s["n"]
            print(f"      {cat:<24} N={s['n']:5d} ({s['ops_s']:6.1f}/s) p50={s['p50_ms']:6.2f}ms p95={s['p95_ms']:6.2f}ms p99={s['p99_ms']:6.2f}ms max={s['max_ms']:6.2f}ms err={s['errors']}", flush=True)
        results["sustained"] = {
            "total_ops": total_ops,
            "total_ops_s": round(total_ops / max(t_s1 - t_s0, 1e-6), 2),
            "proc": sust_proc,
            "by_class": sust_ops,
        }
        print(f"      [proc] CPU={sust_proc['cpu_pct']}% (u={sust_proc['user_cpu_pct']} s={sust_proc['sys_cpu_pct']}), "
              f"RSS={sust_proc['rss_end_mib']}MiB (HWM={sust_proc['hwm_mib']}), rchar={sust_proc['rchar_mib_s']}MiB/s, syscr/s={sust_proc['syscr_s']}, ops/s={results['sustained']['total_ops_s']}", flush=True)

        # ------------------------------------------------------------------
        # Scenario 4: Bursty Saturation & Queue Fairness
        # ------------------------------------------------------------------
        print("[4/5] Bursty saturation & queue fairness...", flush=True)
        # 4a: Park 8 long-poll clients (< MAX_PARKED_LONG_POLL_WAITERS=12), then fire 40 concurrent short+medium requests
        burst_stop = threading.Event()
        ch_cur_resp, _, _ = rpc_call(sock_path, "core.changes", {"wait_ms": 0})
        b_cursor = ch_cur_resp["result"]["next_cursor"]
        parked_threads = []
        parked_results = []
        def park_client(idx):
            resp, dt, err = rpc_call(sock_path, "core.changes", {"cursor": b_cursor, "wait_ms": 2000}, idx)
            parked_results.append((dt, err, resp["result"].get("heartbeat") if resp and "result" in resp else None))
        for k in range(8):
            th = threading.Thread(target=park_client, args=(k,))
            th.start()
            parked_threads.append(th)
        time.sleep(0.15)  # let all 8 park

        burst_lats = []
        burst_errs = Counter()
        burst_order_wait = []
        p0 = read_proc_snapshot(pid)
        barrier = threading.Barrier(40)
        def burst_worker(idx):
            barrier.wait()
            t_submit = time.monotonic()
            if idx < 4:
                w, t, _, _ = all_med[idx % len(all_med)]
                _, dt, err = rpc_call(sock_path, "chat.thread.get", {"workspace_id": w, "local_thread_id": t}, idx)
            elif idx < 8:
                w, t, _, _ = all_norm[idx % len(all_norm)]
                _, dt, err = rpc_call(sock_path, "chat.message.append", {
                    "mutation": {"request_key": f"burst-w-{idx}-{int(t_submit*1000)}", "client_id": client_id},
                    "workspace_id": w,
                    "thread_id": t,
                    "message": {"message_id": f"burst-m-{idx}-{int(t_submit*1000)}", "role": "assistant", "author": "Assistant", "body": "burst write payload"},
                }, idx)
            else:
                w, t, _, _ = all_large[idx % len(all_large)]
                _, dt, err = rpc_call(sock_path, "chat.thread.get", {"workspace_id": w, "local_thread_id": t, "last_n": 20, "include_tools": False}, idx)
            return idx, dt, err

        with concurrent.futures.ThreadPoolExecutor(max_workers=40) as ex:
            futs = [ex.submit(burst_worker, idx) for idx in range(40)]
            for fut in concurrent.futures.as_completed(futs):
                idx, dt, err = fut.result()
                burst_lats.append(dt)
                if err:
                    burst_errs[err] += 1
        p1 = read_proc_snapshot(pid)
        for th in parked_threads:
            th.join()

        # 4b: Queue fairness under sustained heavy pressure:
        # 3 heavy readers (raw socket recv to avoid Python GIL pollution) + 1 writer
        # continuously running while 60 staggered short probes arrive.
        fair_stop = threading.Event()
        med_payloads = [
            json.dumps({"jsonrpc": "2.0", "id": idx, "method": "chat.thread.get", "params": {"workspace_id": w, "local_thread_id": t}}).encode("utf-8") + b"\n"
            for idx, (w, t, _, _) in enumerate(all_med)
        ]
        def heavy_hog(hid):
            payload = med_payloads[hid % len(med_payloads)]
            while not fair_stop.is_set():
                rpc_call_raw(sock_path, payload)
        def write_hog():
            i = 0
            while not fair_stop.is_set():
                w, t, _, _ = all_norm[0]
                rpc_call(sock_path, "chat.message.append", {
                    "mutation": {"request_key": f"fair-w-{i}", "client_id": client_id},
                    "workspace_id": w,
                    "thread_id": t,
                    "message": {"message_id": f"fair-m-{i}", "role": "assistant", "author": "Assistant", "body": "fairness write"},
                }, i)
                i += 1
        hogs = [threading.Thread(target=heavy_hog, args=(h,)) for h in range(3)] + [threading.Thread(target=write_hog)]
        for h in hogs:
            h.start()
        time.sleep(0.1)
        fair_lats = []
        fair_errs = Counter()
        for k in range(60):
            _, dt, err = rpc_call(sock_path, "daemon.storeStatus", {}, k)
            fair_lats.append(dt)
            if err:
                fair_errs[err] += 1
            time.sleep(0.01)
        fair_stop.set()
        for h in hogs:
            h.join()

        fair_sum = summarize_latencies(fair_lats)
        fair_ratio = round(fair_sum["max_ms"] / max(fair_sum["p50_ms"], 0.001), 2)
        results["burst_and_fairness"] = {
            "burst_40_with_8_parked": {
                **summarize_latencies(burst_lats),
                "errors": dict(burst_errs),
                "parked_woken_count": len(parked_results),
                "proc": diff_proc(p0, p1),
            },
            "fairness_short_probe_under_load": {
                **fair_sum,
                "max_to_p50_ratio": fair_ratio,
                "errors": dict(fair_errs),
            },
        }
        b_s = results["burst_and_fairness"]["burst_40_with_8_parked"]
        print(f"      burst(40+8 parked): p50={b_s['p50_ms']:.2f}ms p95={b_s['p95_ms']:.2f}ms max={b_s['max_ms']:.2f}ms errs={b_s['errors']}", flush=True)
        print(f"      fairness probe(60): p50={fair_sum['p50_ms']:.2f}ms p95={fair_sum['p95_ms']:.2f}ms p99={fair_sum['p99_ms']:.2f}ms max={fair_sum['max_ms']:.2f}ms ratio={fair_ratio}x", flush=True)

        # ------------------------------------------------------------------
        # Scenario 5: Change-delivery wake latency decomposition
        # ------------------------------------------------------------------
        print("[5/5] Change-delivery wake latency decomposition (N=30)...", flush=True)
        write_lats = []
        wake_deltas = []
        e2e_lats = []
        w, t, _, _ = all_norm[1]
        for i in range(30):
            cur_resp, _, _ = rpc_call(sock_path, "core.changes", {"wait_ms": 0})
            cur_seq = cur_resp["result"]["next_cursor"]
            wake_res = {}
            def waiter():
                r, dt, e = rpc_call(sock_path, "core.changes", {"cursor": cur_seq, "wait_ms": 3000}, i)
                wake_res["t_done"] = time.monotonic()
                wake_res["err"] = e
                wake_res["entries"] = len(r["result"]["entries"]) if (r and "result" in r) else 0
            wt = threading.Thread(target=waiter)
            wt.start()
            time.sleep(0.015)  # ensure waiter is parked
            t_w0 = time.monotonic()
            _, w_dt, w_err = rpc_call(sock_path, "chat.message.append", {
                "mutation": {"request_key": f"wake-w-{i}", "client_id": client_id},
                "workspace_id": w,
                "thread_id": t,
                "message": {"message_id": f"wake-m-{i}", "role": "assistant", "author": "Assistant", "body": f"wake probe {i}"},
            }, i)
            t_w1 = time.monotonic()
            wt.join()
            if w_err is None and wake_res.get("err") is None and wake_res.get("entries", 0) > 0:
                write_lats.append(w_dt)
                wake_deltas.append(max(0.0, (wake_res["t_done"] - t_w1) * 1000.0))
                e2e_lats.append((wake_res["t_done"] - t_w0) * 1000.0)
        results["wake_decomposition"] = {
            "write_commit": summarize_latencies(write_lats),
            "post_commit_wake_delivery": summarize_latencies(wake_deltas),
            "end_to_end_write_to_wake": summarize_latencies(e2e_lats),
        }
        wd = results["wake_decomposition"]
        print(f"      write_commit p50={wd['write_commit']['p50_ms']:.2f}ms p95={wd['write_commit']['p95_ms']:.2f}ms | "
              f"wake_delivery p50={wd['post_commit_wake_delivery']['p50_ms']:.2f}ms p95={wd['post_commit_wake_delivery']['p95_ms']:.2f}ms | "
              f"e2e p50={wd['end_to_end_write_to_wake']['p50_ms']:.2f}ms", flush=True)

        if args.out:
            with open(args.out, "w") as f:
                json.dump(results, f, indent=2)
            print(f"[done] Wrote {args.out}", flush=True)
        return results
    finally:
        if proc is not None and proc.poll() is None:
            try:
                proc.send_signal(signal.SIGTERM)
                proc.wait(timeout=5)
            except Exception:
                proc.kill()
                proc.wait(timeout=5)
        if log_f is not None:
            log_f.close()
        shutil.rmtree(tmp_dir, ignore_errors=True)


def main():
    p = argparse.ArgumentParser(description="Disposable verde-daemon benchmark suite")
    p.add_argument("--binary", default="./zig-out/bin/verde-daemon", help="Path to verde-daemon binary")
    p.add_argument("--scale", choices=["quick", "realistic"], default="realistic")
    p.add_argument("--tmp-root", default="/var/tmp", help="Directory for disposable DB (use disk-backed fs for real fsync)")
    p.add_argument("--idle-s", type=float, default=6.0)
    p.add_argument("--sustained-s", type=float, default=12.0)
    p.add_argument("--out", default="", help="Optional JSON output path")
    args = p.parse_args()
    run_benchmark(args)


if __name__ == "__main__":
    main()
