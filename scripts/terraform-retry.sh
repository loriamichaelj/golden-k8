#!/usr/bin/env bash
# Run a Terraform command that downloads providers or modules (init, get),
# retrying when the download itself fails. Providers such as tehcyx/kind are
# served from GitHub releases, which now and then answer with an error.
#
#   scripts/terraform-retry.sh <terraform arguments...>
#
# Any other error (bad configuration, lock file mismatch) fails at once.
# Output is shown only when the command finally fails.
set -euo pipefail

attempts=4
what="$*"
log="$(mktemp)"
trap 'rm -f "$log"' EXIT

for attempt in $(seq 1 "$attempts"); do
  if terraform "$@" >"$log" 2>&1; then
    exit 0
  fi
  # Transient download failures only: HTTP errors, timeouts, resets.
  if [ "$attempt" -lt "$attempts" ] \
      && sed 's/\x1b\[[0-9;]*m//g' "$log" | grep -Eqi \
        'Failed to (install|query) provider|Failed to download module|bad response code|timeout|timed out|connection reset|TLS handshake|unexpected EOF|i/o timeout|no such host|50[234] '; then
    delay=$((attempt * 10))
    printf 'terraform %s: download failed (attempt %s/%s), retrying in %ss\n' "$what" "$attempt" "$attempts" "$delay" >&2
    sleep "$delay"
    continue
  fi
  cat "$log" >&2
  exit 1
done
