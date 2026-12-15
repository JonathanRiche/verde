#!/usr/bin/env bash
# Run a command with Cloudflare credentials taken from an Alchemy v2 profile
# (~/.alchemy/profiles/<profile>/cloudflare.json, format alchemy.profile/v1).
#
# This package uses Alchemy 0.93, which cannot read v2 profiles. The v2 CLI
# refreshes OAuth tokens and persists the rotated refresh token itself, so this
# script asks it to refresh first and then passes only the short-lived access
# token to the child process. Nothing is printed.
#
# Usage: ALCHEMY_V2_CLI=/path/to/alchemy@2/bin/cli.js scripts/with-cloudflare-profile.sh <command...>
set -euo pipefail
profile=${ALCHEMY_PROFILE:-default}
file="$HOME/.alchemy/profiles/$profile/cloudflare.json"
[[ -f $file ]] || { echo "no Alchemy v2 Cloudflare profile at $file" >&2; exit 2; }
if [[ -n ${ALCHEMY_V2_CLI:-} ]]; then
  # Run outside any project so no .env is loaded; `profile show` refreshes expired OAuth tokens.
  scratch=$(mktemp -d)
  (cd "$scratch" && node "$ALCHEMY_V2_CLI" profile show --no-input >/dev/null)
  rm -rf -- "$scratch"
fi
read_value() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["values"][sys.argv[2]])' "$file" "$1"; }
expires=$(read_value expires)
if (( expires < ($(date +%s) + 600) * 1000 )); then
  echo "Cloudflare OAuth token in profile '$profile' expires within 10 minutes; set ALCHEMY_V2_CLI to refresh it" >&2
  exit 2
fi
CLOUDFLARE_API_TOKEN=$(read_value access)
CLOUDFLARE_ACCOUNT_ID=$(read_value accountId)
export CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID
exec "$@"
