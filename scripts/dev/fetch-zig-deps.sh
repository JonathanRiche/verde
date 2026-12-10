#!/usr/bin/env bash
# Puts every Zig package the desktop, daemon and client_core builds need into the
# Zig cache, downloading with curl instead of Zig's HTTP client.
#
# Why: Zig 0.17.1's fetcher fails with `TlsInitializationFailed` on networks
# where IPv6 is routed but does not pass traffic (it does not fall back to
# IPv4 the way curl does). Zig checks `<global cache>/p/<hash>.tar.gz` before
# the network and verifies every unpacked package against the manifest hash,
# so the archives placed here are still integrity-checked by Zig.
#
# Usage: scripts/dev/fetch-zig-deps.sh [zig build -D options for the configure check]
# (default: -Dbrowser-backend=native_webview, what the mise build tasks pass).
# Fast when nothing is missing (no network, no Zig invocation).
set -euo pipefail

if (($# == 0)); then
  set -- -Dbrowser-backend=native_webview
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HELPER="$REPO_ROOT/scripts/dev/fetch_zig_deps.py"
MAX_ROUNDS=6

if ! command -v python3 >/dev/null 2>&1; then
  echo "fetch-zig-deps: python3 is required to prefetch Zig dependencies; install python3 (or run 'mise use python') and re-run" >&2
  exit 1
fi
if ! command -v zig >/dev/null 2>&1; then
  echo "fetch-zig-deps: zig is not on PATH; run 'mise install' in $REPO_ROOT" >&2
  exit 1
fi

pkg_dirs=()
for zon in "$REPO_ROOT"/packages/*/build.zig.zon; do
  if grep -q '\.url *=' "$zon"; then
    pkg_dirs+=("$(dirname "$zon")")
  fi
done

# Eager dependencies: read straight from the manifests.
prefetch_out="$(python3 "$HELPER" prefetch "${pkg_dirs[@]}")"
fetched="${prefetch_out##*fetched=}"

needs_configure_check=0
if [[ "$fetched" != "0" || "${VERDE_ZIG_FETCH_CHECK:-0}" == "1" ]]; then
  needs_configure_check=1
fi
for dir in "${pkg_dirs[@]}"; do
  [[ -d "$dir/zig-pkg" ]] || needs_configure_check=1
done
if [[ "$needs_configure_check" == "0" ]]; then
  exit 0
fi

# Lazy dependencies: only Zig's configure step knows which ones this build
# needs. Run it, download whatever it failed to fetch, and repeat until it no
# longer fails on a dependency download.
log_dir="$(mktemp -d "${TMPDIR:-/tmp}/verde-zig-fetch.XXXXXX")"
trap 'rm -rf "$log_dir"' EXIT
for dir in "${pkg_dirs[@]}"; do
  name="$(basename "$dir")"
  for ((round = 1; round <= MAX_ROUNDS; round++)); do
    log="$log_dir/$name-$round.log"
    if (cd "$dir" && zig build -l "$@" >"$log" 2>&1); then
      break
    fi
    status=0
    from_log_out="$(python3 "$HELPER" from-log "$log" "${pkg_dirs[@]}")" || status=$?
    if [[ "$status" == "3" ]]; then
      # Configure failed for a reason other than a download; the real build
      # will report it with full context.
      break
    fi
    if [[ "$status" != "0" ]]; then
      sed -n '1,40p' "$log" >&2
      exit 1
    fi
    if [[ "${from_log_out##*fetched=}" == "0" ]]; then
      echo "fetch-zig-deps: Zig still cannot fetch a dependency for packages/$name:" >&2
      sed -n '1,40p' "$log" >&2
      exit 1
    fi
  done
  if ((round > MAX_ROUNDS)); then
    echo "fetch-zig-deps: packages/$name still needs dependencies after $MAX_ROUNDS rounds:" >&2
    sed -n '1,40p' "$log" >&2
    exit 1
  fi
done
