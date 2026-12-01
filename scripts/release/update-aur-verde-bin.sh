#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "usage: $0 <tag-or-version> <aur-repo-dir> [--force-pkgrel-bump]" >&2
  exit 1
fi

FORCE_PKGREL_BUMP=false
if [[ ${3:-} == "--force-pkgrel-bump" ]]; then
  FORCE_PKGREL_BUMP=true
elif [[ $# -eq 3 ]]; then
  echo "unknown option: $3" >&2
  exit 1
fi

INPUT_VERSION="$1"
AUR_REPO_DIR="$2"

VERSION="${INPUT_VERSION#v}"
TAG="v${VERSION}"
RELEASE_BASE_URL="https://github.com/JonathanRiche/verde/releases/download/${TAG}"
RAW_BASE_URL="https://raw.githubusercontent.com/JonathanRiche/verde/${TAG}"
LINUX_ASSET="verde-${TAG}-linux-x86_64.tar.gz"

if [[ ! -f "${AUR_REPO_DIR}/PKGBUILD" || ! -f "${AUR_REPO_DIR}/.SRCINFO" ]]; then
  echo "aur repo dir must contain PKGBUILD and .SRCINFO: ${AUR_REPO_DIR}" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

SHA_FILE="${WORK_DIR}/SHA256SUMS.txt"
LICENSE_FILE="${WORK_DIR}/LICENSE"

curl -fL --retry 5 --retry-delay 2 \
  -o "${SHA_FILE}" \
  "${RELEASE_BASE_URL}/SHA256SUMS.txt"
curl -fL --retry 5 --retry-delay 2 \
  -o "${LICENSE_FILE}" \
  "${RAW_BASE_URL}/LICENSE"

LINUX_SHA="$(awk -v asset="${LINUX_ASSET}" '$2 == asset { print $1 }' "${SHA_FILE}")"
LICENSE_SHA="$(sha256sum "${LICENSE_FILE}" | awk '{ print $1 }')"

if [[ -z "${LINUX_SHA}" || -z "${LICENSE_SHA}" ]]; then
  echo "failed to resolve release checksums for ${TAG}" >&2
  exit 1
fi

PKGBUILD="${AUR_REPO_DIR}/PKGBUILD"
SRCINFO="${AUR_REPO_DIR}/.SRCINFO"
ORIGINAL_PKGBUILD="${WORK_DIR}/PKGBUILD.original"
ORIGINAL_SRCINFO="${WORK_DIR}/.SRCINFO.original"
CURRENT_VERSION="$(sed -n -E 's/^pkgver=(.+)$/\1/p' "${PKGBUILD}")"
CURRENT_PKGREL="$(sed -n -E 's/^pkgrel=([0-9]+)$/\1/p' "${PKGBUILD}")"

if [[ -z "${CURRENT_VERSION}" || ! "${CURRENT_PKGREL}" =~ ^[0-9]+$ ]]; then
  echo "failed to resolve current pkgver/pkgrel from ${PKGBUILD}" >&2
  exit 1
fi

cp "${PKGBUILD}" "${ORIGINAL_PKGBUILD}"
cp "${SRCINFO}" "${ORIGINAL_SRCINFO}"

# Canonical runtime dependencies. The GUI (Palette) is pure Zig and dlopens
# Vulkan; the WPE browser helper links WPE WebKit, libsoup, GLib and EGL;
# libfff_c links zlib and libgcc_s. The whole depends array is rewritten from
# this list so dependencies dropped upstream (SDL3, freetype, X11, ...) also
# disappear from the AUR package.
DEPENDS=(
  "gcc-libs"
  "glibc"
  "zlib"
  "vulkan-icd-loader"
  "glib2"
  "libglvnd"
  "libsoup3"
  # The helper uses WPE WebKit APIs added in 2.52 and only the WPE Platform
  # backend, so it needs neither libwpe nor wpebackend-fdo.
  "wpewebkit>=2.52"
  # wpewebkit lists it only as an optdepend, but without its autoaudiosink
  # every page with audio or video crashes the web process. Extra codecs
  # (gst-plugins-bad, gst-libav) stay optional: missing ones fail gracefully.
  "gst-plugins-good"
)

sed -i -E "s/^pkgver=.*/pkgver=${VERSION}/" "${PKGBUILD}"
sed -i -E "/^sha256sums=\(/,/^\)/c\\sha256sums=(\\n  '${LINUX_SHA}'\\n  '${LICENSE_SHA}'\\n)" "${PKGBUILD}"

depends_list="$(printf '%s\n' "${DEPENDS[@]}")"
awk -v deps="${depends_list}" '
  /^depends=\(/ {
    print "depends=("
    n = split(deps, list, "\n")
    for (i = 1; i <= n; i++) if (list[i] != "") print "  '\''" list[i] "'\''"
    print ")"
    skipping = 1
    next
  }
  skipping && /^\)/ { skipping = 0; next }
  skipping { next }
  { print }
' "${PKGBUILD}" > "${PKGBUILD}.tmp"
mv "${PKGBUILD}.tmp" "${PKGBUILD}"

if ! grep -Fq "'zenity: native folder picker integration'" "${PKGBUILD}"; then
  awk '
    /^\)/ && in_optdepends {
      print "  '\''zenity: native folder picker integration'\''"
      in_optdepends = 0
    }
    /^optdepends=\(/ { in_optdepends = 1 }
    { print }
  ' "${PKGBUILD}" > "${PKGBUILD}.tmp"
  mv "${PKGBUILD}.tmp" "${PKGBUILD}"
fi

if ! grep -Fq '${pkgdir}/usr/bin/verde-launch' "${PKGBUILD}"; then
  awk '
    {
      print
      if (saw_verde_wrapper_end && $0 == "EOF") {
        print ""
        print "  install -Dm755 /dev/stdin \"${pkgdir}/usr/bin/verde-launch\" <<'\''EOF'\''"
        print "#!/usr/bin/env bash"
        print "set -euo pipefail"
        print "exec /usr/lib/verde/verde-launch \"$@\""
        print "EOF"
        saw_verde_wrapper_end = 0
      }
      if ($0 == "exec /usr/lib/verde/verde \"\$@\"") {
        saw_verde_wrapper_end = 1
      }
    }
  ' "${PKGBUILD}" > "${PKGBUILD}.tmp"
  mv "${PKGBUILD}.tmp" "${PKGBUILD}"
fi

# The flat /usr/lib/verde install dropped share/verde, so packaged binaries
# could not resolve provider_bridge.mjs (ProviderBridgeNotFound in Claude
# chats). Preserve the release bin/ + share/ layout so the executable's
# ../share/verde probe works, and point the wrappers at bin/.
if ! grep -Fq '${install_root}/share/verde' "${PKGBUILD}"; then
  awk '
    $0 == "  cp -a \"${release_root}/bin/.\" \"${install_root}/\"" {
      print "  install -d \"${install_root}/share\""
      print "  cp -a \"${release_root}/bin\" \"${install_root}/bin\""
      print "  cp -a \"${release_root}/share/verde\" \"${install_root}/share/verde\""
      next
    }
    $0 == "exec /usr/lib/verde/verde \"$@\"" {
      print "exec /usr/lib/verde/bin/verde \"$@\""
      next
    }
    $0 == "exec /usr/lib/verde/verde-launch \"$@\"" {
      print "exec /usr/lib/verde/bin/verde-launch \"$@\""
      next
    }
    { print }
  ' "${PKGBUILD}" > "${PKGBUILD}.tmp"
  mv "${PKGBUILD}.tmp" "${PKGBUILD}"
fi

awk \
  -v version="${VERSION}" \
  -v linux_sha="${LINUX_SHA}" \
  -v license_sha="${LICENSE_SHA}" \
  '
  BEGIN {
    sha_index = 0
  }
  {
    if ($1 == "pkgver" && $2 == "=") {
      print "\tpkgver = " version
      next
    }
    if ($1 == "source" && $2 == "=" && index($0, "linux-x86_64.tar.gz")) {
      print "\tsource = verde-bin-" version ".tar.gz::https://github.com/JonathanRiche/verde/releases/download/v" version "/verde-v" version "-linux-x86_64.tar.gz"
      next
    }
    if ($1 == "source" && $2 == "=" && index($0, "raw.githubusercontent.com/JonathanRiche/verde")) {
      print "\tsource = LICENSE::https://raw.githubusercontent.com/JonathanRiche/verde/v" version "/LICENSE"
      next
    }
    if ($1 == "sha256sums" && $2 == "=") {
      if (sha_index == 0) {
        print "\tsha256sums = " linux_sha
        sha_index += 1
        next
      }
      if (sha_index == 1) {
        print "\tsha256sums = " license_sha
        sha_index += 1
        next
      }
    }
    print
  }
  ' "${SRCINFO}" > "${SRCINFO}.tmp"
mv "${SRCINFO}.tmp" "${SRCINFO}"

awk -v deps="${depends_list}" '
  /^\tdepends = / {
    if (!inserted) {
      n = split(deps, list, "\n")
      for (i = 1; i <= n; i++) if (list[i] != "") print "\tdepends = " list[i]
      inserted = 1
    }
    next
  }
  /^\toptdepends = / && !inserted {
    n = split(deps, list, "\n")
    for (i = 1; i <= n; i++) if (list[i] != "") print "\tdepends = " list[i]
    inserted = 1
  }
  { print }
' "${SRCINFO}" > "${SRCINFO}.tmp"
mv "${SRCINFO}.tmp" "${SRCINFO}"

if ! grep -Fq $'\toptdepends = zenity: native folder picker integration' "${SRCINFO}"; then
  awk '
    /^\tpkgname = / && !inserted {
      print "\toptdepends = zenity: native folder picker integration"
      inserted = 1
    }
    { print }
  ' "${SRCINFO}" > "${SRCINFO}.tmp"
  mv "${SRCINFO}.tmp" "${SRCINFO}"
fi

if [[ "${CURRENT_VERSION}" != "${VERSION}" ]]; then
  NEXT_PKGREL=1
elif [[ "${FORCE_PKGREL_BUMP}" == true ]] || \
  ! cmp -s "${ORIGINAL_PKGBUILD}" "${PKGBUILD}" || \
  ! cmp -s "${ORIGINAL_SRCINFO}" "${SRCINFO}"; then
  NEXT_PKGREL=$((CURRENT_PKGREL + 1))
else
  NEXT_PKGREL="${CURRENT_PKGREL}"
fi

sed -i -E "s/^pkgrel=.*/pkgrel=${NEXT_PKGREL}/" "${PKGBUILD}"
awk -v pkgrel="${NEXT_PKGREL}" '
  $1 == "pkgrel" && $2 == "=" {
    print "\tpkgrel = " pkgrel
    next
  }
  { print }
' "${SRCINFO}" > "${SRCINFO}.tmp"
mv "${SRCINFO}.tmp" "${SRCINFO}"

echo "Updated verde-bin metadata to ${TAG}"
echo "pkgrel: ${NEXT_PKGREL}"
echo "linux sha256: ${LINUX_SHA}"
echo "license sha256: ${LICENSE_SHA}"
