#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <version> <output-dir>" >&2
  exit 1
fi

VERSION="$1"
OUTPUT_DIR="$2"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DESKTOP_ROOT="$REPO_ROOT/packages/desktop"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CALLER_ROOT="$(pwd)"
if [[ "$OUTPUT_DIR" != /* ]]; then
  OUTPUT_DIR="$CALLER_ROOT/$OUTPUT_DIR"
fi
ARCH="$(uname -m)"

case "$ARCH" in
  x86_64) ARCH="x86_64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *)
    echo "unsupported architecture: $ARCH" >&2
    exit 1
    ;;
esac

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

PREFIX_DIR="$WORK_DIR/prefix"
PACKAGE_ROOT="$WORK_DIR/verde-${VERSION}-linux-${ARCH}"

strip_debug_symbols() {
  local path="$1"

  if [[ ! -f "$path" ]]; then
    return
  fi

  strip --strip-debug "$path"
}

normalize_fff_dependency() {
  local path="$1"
  local original_needed="$2"
  local replacement_needed="$3"

  if [[ ! -f "$path" ]]; then
    return
  fi

  local needed_entries
  needed_entries="$(readelf -d "$path")"
  if ! grep -Fq "[$original_needed]" <<<"$needed_entries"; then
    # Already relative (NEEDED [libfff_c.so] + RUNPATH [$ORIGIN]); nothing to fix.
    return
  fi

  if ! command -v patchelf >/dev/null 2>&1; then
    echo "error: $path has an absolute NEEDED entry $original_needed; install patchelf so packaging can rewrite it to $replacement_needed" >&2
    exit 1
  fi

  patchelf --replace-needed "$original_needed" "$replacement_needed" "$path"
}

copy_runtime_library() {
  local library_name="$1"
  local destination_dir="$2"
  local library_path=""

  if command -v ldconfig >/dev/null 2>&1; then
    library_path="$(ldconfig -p | awk -v name="$library_name" '$1 == name && path == "" { path = $NF } END { print path }')"
  fi

  if [[ -z "$library_path" && -e "/usr/lib/x86_64-linux-gnu/$library_name" ]]; then
    library_path="/usr/lib/x86_64-linux-gnu/$library_name"
  fi

  if [[ -z "$library_path" || ! -e "$library_path" ]]; then
    echo "missing required runtime library: $library_name" >&2
    exit 1
  fi

  cp -a "$(readlink -f "$library_path")" "$destination_dir/"
  local real_name
  real_name="$(basename "$(readlink -f "$library_path")")"
  if [[ "$real_name" != "$library_name" ]]; then
    ln -sfn "$real_name" "$destination_dir/$library_name"
  fi
  if command -v readelf >/dev/null 2>&1; then
    local soname
    soname="$(readelf -d "$(readlink -f "$library_path")" | awk '/SONAME/ && soname == "" { gsub(/[\[\]]/, "", $5); soname = $5 } END { print soname }')"
    if [[ -n "$soname" && "$soname" != "$real_name" ]]; then
      ln -sfn "$real_name" "$destination_dir/$soname"
    fi
  fi
}

write_linux_launcher() {
  local launcher_path="$1"

  cat > "$launcher_path" <<'EOF'
#!/usr/bin/env sh
script_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"

check_wpe_runtime() {
  helper="$script_dir/verde-browser-linux"
  if [ ! -x "$helper" ] || ! command -v ldd >/dev/null 2>&1; then
    return
  fi
  missing="$(ldd "$helper" 2>/dev/null | awk '/not found/ { print $1 }' | sort -u | tr '\n' ' ')"
  if [ -z "$missing" ]; then
    return
  fi
  message="Verde's Linux browser pane needs WPE WebKit runtime libraries. Missing: $missing"
  echo "$message" >&2
  echo "Install WPE WebKit packages for your distro, then reopen Verde." >&2
  if command -v notify-send >/dev/null 2>&1; then
    notify-send "Verde needs WPE WebKit" "$message"
  fi
}

check_wpe_runtime
if command -v setsid >/dev/null 2>&1; then
  setsid "$script_dir/verde" >/dev/null 2>&1 &
else
  "$script_dir/verde" >/dev/null 2>&1 &
fi
EOF
  chmod 755 "$launcher_path"
}

mkdir -p "$OUTPUT_DIR"
# Release artifacts must not inherit CPU features from the CI runner. GitHub's
# AMD runners can otherwise emit SSE4a instructions that crash on Intel CPUs.
# The legacy wpebackend-fdo backend needs WPE WebKit's legacy libwpe API, which
# distros are dropping (Arch's wpewebkit 2.54 ships without it). A helper built
# with it fails to load there, so releases ship only the WPE Platform backend.
BUILD_ARGS=(zig build --release=safe -p "$PREFIX_DIR" -Dcpu=baseline -Dbrowser-backend=native_webview -Dbrowser-linux-fdo=false -Dversion="$VERSION")

cd "$DESKTOP_ROOT"
"${BUILD_ARGS[@]}"

cd "$REPO_ROOT"
zig build daemon server --release=safe -Dcpu=baseline -Dversion="$VERSION" --prefix "$PREFIX_DIR"
(
  cd "$REPO_ROOT/packages/web_app"
  zig build --release=safe -Dcpu=baseline --prefix "$PREFIX_DIR"
  bun install --frozen-lockfile
  bun run build
)
rm -rf "$PREFIX_DIR/share/verde/web"
cp -a "$REPO_ROOT/packages/web_app/dist" "$PREFIX_DIR/share/verde/web"

mkdir -p \
  "$PACKAGE_ROOT/bin" \
  "$PACKAGE_ROOT/share/verde" \
  "$PACKAGE_ROOT/share/applications" \
  "$PACKAGE_ROOT/share/pixmaps" \
  "$PACKAGE_ROOT/share/icons/hicolor/256x256/apps"

install -m 755 "$PREFIX_DIR/bin/verde" "$PACKAGE_ROOT/bin/verde"
install -m 755 "$PREFIX_DIR/bin/verde-gui" "$PACKAGE_ROOT/bin/verde-gui"
install -m 755 "$PREFIX_DIR/bin/verde-server" "$PACKAGE_ROOT/bin/verde-server"
install -m 755 "$PREFIX_DIR/bin/verde-daemon" "$PACKAGE_ROOT/bin/verde-daemon"
install -m 755 "$PREFIX_DIR/bin/verde-web" "$PACKAGE_ROOT/bin/verde-web"
install -m 755 "$PREFIX_DIR/bin/libfff_c.so" "$PACKAGE_ROOT/bin/libfff_c.so"
if [[ -x "$PREFIX_DIR/bin/verde-browser-linux" ]]; then
  install -m 755 "$PREFIX_DIR/bin/verde-browser-linux" "$PACKAGE_ROOT/bin/verde-browser-linux"
fi
write_linux_launcher "$PACKAGE_ROOT/bin/verde-launch"
# hicolor/256x256 must hold a 256x256 image; verde_logo.png is 315x366, so ship
# the committed square render (regenerate it from verde_logo.png if the logo changes).
install -m 644 "$REPO_ROOT/assets/verde-icon-256.png" "$PACKAGE_ROOT/share/pixmaps/verde.png"
install -m 644 "$REPO_ROOT/assets/verde-icon-256.png" "$PACKAGE_ROOT/share/icons/hicolor/256x256/apps/verde.png"
printf '%s\n' "$VERSION" > "$PACKAGE_ROOT/share/verde/VERSION"
install -m 644 "$PREFIX_DIR/share/verde/provider_bridge.mjs" "$PACKAGE_ROOT/share/verde/provider_bridge.mjs"
cp -a "$PREFIX_DIR/share/verde/web" "$PACKAGE_ROOT/share/verde/web"
install -m 755 "$REPO_ROOT/scripts/release/install-linux-local.sh" "$PACKAGE_ROOT/install-local.sh"
install -m 644 "$REPO_ROOT/README.md" "$PACKAGE_ROOT/README.md"

if [[ -e "$PACKAGE_ROOT/share/verde/node_modules" ]]; then
  echo "package unexpectedly contains share/verde/node_modules" >&2
  exit 1
fi

normalize_fff_dependency \
  "$PACKAGE_ROOT/bin/verde-gui" \
  "$REPO_ROOT/vendor/fff/target/release/libfff_c.so" \
  "libfff_c.so"

strip_debug_symbols "$PACKAGE_ROOT/bin/verde"
strip_debug_symbols "$PACKAGE_ROOT/bin/verde-gui"
strip_debug_symbols "$PACKAGE_ROOT/bin/verde-browser-linux"
strip_debug_symbols "$PACKAGE_ROOT/bin/libfff_c.so"

cat > "$PACKAGE_ROOT/share/applications/verde.desktop" <<'EOF'
[Desktop Entry]
Version=1.0
Type=Application
Name=Verde
Comment=Run coding agents side by side
Exec=verde-launch
Icon=verde
Terminal=false
Categories=Development;
StartupNotify=false
StartupWMClass=com.verde.native
EOF
cat > "$PACKAGE_ROOT/share/applications/verde-url-handler.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Open in Verde
NoDisplay=true
Exec=verde links open %u
Icon=verde
Terminal=false
MimeType=x-scheme-handler/verde;
EOF

verify_package_layout() {
  local root="$1"
  local bad=""

  bad="$(find "$root" -type l -print -quit)"
  if [[ -n "$bad" ]]; then
    echo "package unexpectedly contains a symlink: $bad" >&2
    exit 1
  fi

  bad="$(find "$root" -type f -links +1 -print -quit)"
  if [[ -n "$bad" ]]; then
    echo "package unexpectedly contains a hard link: $bad" >&2
    exit 1
  fi

  for dir in bin lib; do
    if [[ -d "$root/$dir" ]]; then
      bad="$(find "$root/$dir" -type f -empty -print -quit)"
      if [[ -n "$bad" ]]; then
        echo "package unexpectedly contains an empty file in $dir/: $bad" >&2
        exit 1
      fi
    fi
  done

  local entry base
  for entry in "$root"/* "$root"/.[!.]* "$root"/..?*; do
    [[ -e "$entry" || -L "$entry" ]] || continue
    base="$(basename "$entry")"
    case "$base" in
      bin|lib|share|install-local.sh|README.md) ;;
      *)
        echo "package contains unexpected top-level entry: $base" >&2
        exit 1
        ;;
    esac
  done

  if [[ -d "$root/share" ]]; then
    for entry in "$root/share"/* "$root/share"/.[!.]* "$root/share"/..?*; do
      [[ -e "$entry" || -L "$entry" ]] || continue
      base="$(basename "$entry")"
      case "$base" in
        verde|applications|pixmaps|icons) ;;
        *)
          echo "package contains unexpected share/ entry: $base" >&2
          exit 1
          ;;
      esac
    done
  fi
}

verify_package_layout "$PACKAGE_ROOT"

tar -C "$WORK_DIR" -czf "$OUTPUT_DIR/verde-${VERSION}-linux-${ARCH}.tar.gz" "$(basename "$PACKAGE_ROOT")"
