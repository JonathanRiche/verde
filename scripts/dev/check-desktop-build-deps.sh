#!/usr/bin/env bash
# Preflight for the desktop build tasks. Lists every missing dependency with
# the command that fixes it; `mise run setup` installs all of them.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# What the Linux browser helper links (packages/desktop/build.zig).
WEBVIEW_PKG_CONFIG=(wpe-webkit-2.0 wpe-platform-2.0)
WPE_MIN_VERSION="2.52"

problems=()

for cmd in zig bun cargo; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    problems+=("missing $cmd: run \`mise install\` (Zig, Bun and Rust are pinned in mise.toml)")
  fi
done

# scripts/dev/fetch-zig-deps.sh downloads Zig packages with these instead of
# Zig's own HTTP client.
for cmd in curl python3 git; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    problems+=("missing $cmd (used to download Zig packages): install it with your package manager (Arch: pacman -S $cmd, Debian/Ubuntu: apt-get install $cmd, Fedora: dnf install $cmd)")
  fi
done

if [[ ! -d "$REPO_ROOT/node_modules/@anthropic-ai/claude-agent-sdk" ]]; then
  problems+=("missing provider bridge dependencies in node_modules: run \`mise run setup\` (or \`bun install --frozen-lockfile --production\`)")
fi

if [[ "$(uname -s)" == "Linux" && "${VERDE_BROWSER_BACKEND:-native_webview}" == "native_webview" ]]; then
  if ! command -v pkg-config >/dev/null 2>&1; then
    problems+=("missing pkg-config and WPE WebKit 2.0: run \`mise run setup\`")
  elif ! pkg-config --exists "${WEBVIEW_PKG_CONFIG[@]}"; then
    problems+=("missing WPE WebKit 2.0 with the WPE Platform API (pkg-config ${WEBVIEW_PKG_CONFIG[*]}): run \`mise run setup\` (Arch: wpewebkit, Debian/Ubuntu: libwpewebkit-2.0-dev, Fedora: wpewebkit-devel)")
  elif ! pkg-config --atleast-version="$WPE_MIN_VERSION" wpe-webkit-2.0; then
    problems+=("WPE WebKit $(pkg-config --modversion wpe-webkit-2.0) is too old; Verde needs >= $WPE_MIN_VERSION")
  fi
fi

if ((${#problems[@]} > 0)); then
  echo "desktop build dependencies are not ready:" >&2
  printf '  - %s\n' "${problems[@]}" >&2
  exit 1
fi
