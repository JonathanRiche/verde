#!/usr/bin/env bash
# Upload the release files to a draft, retrying each one, and publish the draft
# only once GitHub holds every file in full. Safe to run again after a failure:
# it goes on with the draft that is there. Needs gh with GH_TOKEN and GH_REPO.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <tag> <files-dir>" >&2
  exit 1
fi

export TAG="$1"
FILES_DIR="$2"
ATTEMPTS=5
RETRY_SECONDS="${RELEASE_RETRY_SECONDS:-15}"
# A normal upload takes seconds. A stuck one is cut off here.
UPLOAD_TIMEOUT="${RELEASE_UPLOAD_TIMEOUT:-300}"

shopt -s nullglob
FILES=("$FILES_DIR"/*)
if [[ ${#FILES[@]} -eq 0 ]]; then
  echo "no release files in $FILES_DIR" >&2
  exit 1
fi

retry() {
  local attempt
  for ((attempt = 1; attempt <= ATTEMPTS; attempt++)); do
    if "$@"; then return 0; fi
    echo "attempt $attempt of $ATTEMPTS failed: $*" >&2
    if ((attempt < ATTEMPTS)); then sleep "$RETRY_SECONDS"; fi
  done
  return 1
}

# Prints "true" for a draft, "false" for a published release and "none" when
# there is no release yet. Reads the list, because "gh release view" also says
# "release not found" when GitHub fails for a moment.
draft_state() {
  local out
  out="$(timeout 60 gh api --paginate "repos/$GH_REPO/releases?per_page=100" \
    --jq '.[] | select(.tag_name == env.TAG) | .draft')" || return 1
  case "$out" in
    "") echo none ;;
    true | false) echo "$out" ;;
    *) echo "more than one release for $TAG" >&2; return 1 ;;
  esac
}

# Looks first on every attempt: a create that timed out may have worked.
ensure_release() {
  STATE="$(draft_state)" || return 1
  [[ "$STATE" == none ]] || return 0
  timeout 60 gh release create "$TAG" --draft --verify-tag --title "$TAG" --generate-notes >/dev/null || return 1
  STATE=true
}

upload_file() {
  timeout "$UPLOAD_TIMEOUT" gh release upload "$TAG" "$1" --clobber
}

expected_files() {
  local file
  for file in "${FILES[@]}"; do
    printf '%s %s uploaded\n' "$(basename "$file")" "$(wc -c < "$file" | tr -d ' ')"
  done | LC_ALL=C sort
}

all_files_there() {
  local remote
  remote="$(timeout 60 gh release view "$TAG" --json assets --jq '.assets[] | "\(.name) \(.size) \(.state)"')" || return 1
  diff <(expected_files) <(printf '%s\n' "$remote" | LC_ALL=C sort) >&2
}

# A create that timed out can show up late, as a second draft.
one_draft() {
  [[ "$(draft_state)" == true ]]
}

publish_draft() {
  timeout 60 gh release edit "$TAG" --draft=false >/dev/null
}

retry ensure_release
if [[ "$STATE" == false ]]; then
  # Replacing a file takes it away first, so a published release stays as it is.
  echo "$TAG is already published; checking its files only"
  retry all_files_there
  exit 0
fi

for file in "${FILES[@]}"; do
  echo "uploading $(basename "$file")"
  retry upload_file "$file"
done
retry all_files_there
retry one_draft
retry publish_draft
echo "published $TAG with ${#FILES[@]} files"
