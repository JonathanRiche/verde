#!/usr/bin/env bash
# Prints the SHA-256 fingerprints that https://verdeai.link/.well-known/assetlinks.json must list
# (packages/links/src/lib/app_links.ts): the Play app signing key of a release on Play and,
# given a bundle, its upload key. Fingerprints are public; the service account stays in env.
# Usage: PLAY_SERVICE_ACCOUNT_JSON=... signing-certificates.sh <version code> [app-release.aab]
set -euo pipefail
version=$1
bundle=${2:-}
if [ -n "$bundle" ]; then
  echo "Upload key: $(keytool -printcert -jarfile "$bundle" | sed -n 's/^[[:space:]]*SHA256: //p')"
fi
key=$(mktemp)
trap 'rm -f "$key"' EXIT
jq -r .private_key <<<"$PLAY_SERVICE_ACCOUNT_JSON" > "$key"
b64() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
now=$(date +%s)
header=$(printf '{"alg":"RS256","typ":"JWT"}' | b64)
claims=$(jq -cn --arg iss "$(jq -r .client_email <<<"$PLAY_SERVICE_ACCOUNT_JSON")" --argjson now "$now" \
  '{iss:$iss,scope:"https://www.googleapis.com/auth/androidpublisher",aud:"https://oauth2.googleapis.com/token",iat:$now,exp:($now+600)}' | b64)
signature=$(printf '%s.%s' "$header" "$claims" | openssl dgst -sha256 -sign "$key" | b64)
token=$(curl -fsS https://oauth2.googleapis.com/token \
  -d grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer -d "assertion=$header.$claims.$signature" | jq -r .access_token)
[ -n "${GITHUB_ACTIONS:-}" ] && echo "::add-mask::$token"
# Play generates the signed APKs a little after an upload is committed.
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  if response=$(curl -sS -w '\n%{http_code}' -H "Authorization: Bearer $token" \
    "https://androidpublisher.googleapis.com/androidpublisher/v3/applications/dev.verdeai.app/generatedApks/$version"); then
    status=${response##*$'\n'}
    body=${response%$'\n'*}
    if [ "$status" = 200 ]; then
      hashes=$(jq -r '[.generatedApks[]?.certificateSha256Hash] | unique[]' <<<"$body")
      if [ -n "$hashes" ]; then
        while read -r hash; do
          # The API may return hex, base64 or base64url; print colon-separated upper-case hex.
          hex=$(python3 -c 'import base64, binascii, re, sys
h = sys.argv[1].strip()
if re.fullmatch(r"(?:[0-9a-fA-F]{2}:?){32}", h): print(h.replace(":", "").lower()); sys.exit()
raw = base64.urlsafe_b64decode(h.replace("+", "-").replace("/", "_") + "=" * (-len(h) % 4))
print(binascii.hexlify(raw).decode() if len(raw) == 32 else "")' "$hash")
          if [ -z "$hex" ]; then echo "Play app signing key (raw): $hash"; continue; fi
          echo "Play app signing key: $(sed 's/../&:/g; s/:$//' <<<"$hex" | tr a-f A-F)"
        done <<<"$hashes"
        exit 0
      fi
    else
      echo "Play API returned HTTP $status: $(jq -c '.error | {code, status, message}' <<<"$body" 2>/dev/null || echo unreadable)"
      [ "$status" = 404 ] || exit 1
    fi
  fi
  sleep 30
done
echo "Play app signing key: unavailable"
exit 1
