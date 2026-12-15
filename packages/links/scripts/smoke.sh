#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 || ! $1 =~ ^http://(localhost|127\.0\.0\.1):([0-9]+)/?$ ]]; then
  echo "Usage: bash scripts/smoke.sh http://localhost:8787 /path/to/verde" >&2
  exit 2
fi
port=${BASH_REMATCH[2]}
export VERDE_LINKS_URL="http://localhost:$port"
verde=$2
tmp=$(mktemp -d)
export HOME="$tmp" XDG_DATA_HOME="$tmp/data"
slugs=()
cleanup() {
  for slug in "${slugs[@]}"; do
    "$verde" share delete "$slug" --json >/dev/null || true
  done
  rm -rf -- "$tmp"
}
trap cleanup EXIT
mkdir "$tmp/site"
printf '<body>Verde site smoke</body>' > "$tmp/site/index.html"
printf 'Verde file smoke' > "$tmp/note.txt"

for path in "$tmp/site" "$tmp/note.txt"; do
  result=$("$verde" share "$path" --json)
  slug=$(jq -er 'select(.status == "active") | .slug | select(test("^[abcdefghijkmnpqrstuvwxyz23456789]{10}$"))' <<<"$result")
  slugs+=("$slug")
  host="$slug.localhost:$port"
  page=$(curl --noproxy '*' -fsS --max-time 10 -H "Host: $host" "$VERDE_LINKS_URL/")
  if [[ -d $path ]]; then
    grep -Fq 'Verde site smoke' <<<"$page"
    grep -Fq 'Shared with Verde' <<<"$page"
  else
    grep -Fq 'Verde file smoke' <<<"$page"
    curl --noproxy '*' -fsS --max-time 10 -H "Host: $host" "$VERDE_LINKS_URL/note.txt" | cmp - "$path"
  fi
done

list=$("$verde" share list --json)
for slug in "${slugs[@]}"; do
  jq -e --arg slug "$slug" 'any(.links[]; .slug == $slug)' <<<"$list" >/dev/null
  "$verde" share delete "$slug" --json | jq -e '.ok == true' >/dev/null
done
slugs=()
echo 'Site and file published, served, listed and deleted.'
