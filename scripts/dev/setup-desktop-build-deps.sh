#!/usr/bin/env bash
# Installs desktop build dependencies, then runs the same check the build tasks use.
# Safe to re-run: each step is skipped when it is already satisfied. Zig, Bun and
# Rust come from mise.toml (`mise run` installs them before this script runs).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# What the Linux browser helper links (packages/desktop/build.zig).
WEBVIEW_PKG_CONFIG=(wpe-webkit-2.0 wpe-platform-2.0)
root_command_needed=""

# Runs a package-manager command as root. Without a terminal sudo cannot ask for
# a password, so remember the one-time command and report it at the end.
as_root() {
  if [[ "$(id -u)" -eq 0 ]]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1 && { [[ -t 0 ]] || sudo -n true 2>/dev/null; }; then
    sudo "$@"
  else
    root_command_needed="sudo $*"
  fi
}

linux_system_deps_ready() {
  command -v pkg-config >/dev/null 2>&1 &&
    pkg-config --exists "${WEBVIEW_PKG_CONFIG[@]}" &&
    command -v clang >/dev/null 2>&1
}

# WPE WebKit for the browser helper, clang/libclang for the vendored fff
# library's bindgen step, and GStreamer's good plugins, without which pages with
# audio or video crash the WPE web process at runtime.
install_linux_system_deps() {
  if linux_system_deps_ready; then
    return
  fi

  echo "installing desktop build dependencies (pkg-config, clang, WPE WebKit 2.0, GStreamer good plugins)"
  if command -v pacman >/dev/null 2>&1; then
    as_root pacman -S --needed --noconfirm pkgconf clang wpewebkit gst-plugins-good
  elif command -v apt-get >/dev/null 2>&1; then
    as_root apt-get install -y pkg-config clang libclang-dev libwpewebkit-2.0-dev gstreamer1.0-plugins-good
  elif command -v dnf >/dev/null 2>&1; then
    as_root dnf install -y pkgconf-pkg-config clang clang-devel wpewebkit-devel gstreamer1-plugins-good
  else
    echo "unsupported package manager; install pkg-config, clang/libclang and WPE WebKit 2.0 (with the WPE Platform API) development packages" >&2
  fi
}

# Provider bridge dependencies need no root, so install them even when the
# system packages below still need a manual sudo step.
if command -v bun >/dev/null 2>&1 && [[ ! -d "$REPO_ROOT/node_modules/@anthropic-ai/claude-agent-sdk" ]]; then
  echo "installing provider bridge dependencies (bun install --frozen-lockfile --production)"
  bun_tmpdir_owned=""
  if [[ -n "${BUN_TMPDIR:-}" ]]; then
    bun_tmpdir="$BUN_TMPDIR"
    mkdir -p "$bun_tmpdir"
  else
    bun_tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/verde-bun-tmp.XXXXXX")"
    bun_tmpdir_owned="$bun_tmpdir"
    trap 'rm -rf -- "$bun_tmpdir_owned"' EXIT
  fi
  (cd "$REPO_ROOT" && BUN_TMPDIR="$bun_tmpdir" bun install --frozen-lockfile --production)
  if [[ -n "$bun_tmpdir_owned" ]]; then
    rm -rf -- "$bun_tmpdir_owned"
    bun_tmpdir_owned=""
  fi
fi

if [[ "$(uname -s)" == "Linux" && "${VERDE_BROWSER_BACKEND:-native_webview}" == "native_webview" ]]; then
  install_linux_system_deps
fi

if [[ -n "$root_command_needed" ]]; then
  echo "installing system packages needs root, and sudo cannot prompt here." >&2
  echo "run once in a terminal: $root_command_needed" >&2
  echo "then re-run: mise run setup" >&2
  exit 1
fi

bash "$REPO_ROOT/scripts/dev/check-desktop-build-deps.sh"
bash "$REPO_ROOT/scripts/dev/fetch-zig-deps.sh"
echo "desktop build dependencies are ready; next: mise run dev-build"
