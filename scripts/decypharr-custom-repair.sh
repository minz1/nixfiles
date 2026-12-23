#!/usr/bin/env bash
set -euo pipefail

entries="$(find "$@" -type l -print0 | xargs -0r realpath -mz -- | jq -Rsr --arg prefix "$DECYPHARR_ALL_DIR/" '
    split("\u0000")
    | map(select(startswith($prefix)) | ltrimstr($prefix) | select(contains("/")) | split("/")[0])
    | unique[] | @uri')"

if [ -z "$entries" ]; then
    echo "decypharr-custom-repair: no custom releases to check"
    exit 0
fi

queued=0
failed=0
while IFS= read -r entry; do
    [ $((queued + failed)) -eq 0 ] || sleep 2
    if curl -K "$CURL_CONFIG" -fsS --connect-timeout 5 --max-time 60 \
        --retry 5 --retry-delay 10 --retry-connrefused \
        -o /dev/null -X POST "$DECYPHARR_URL/api/repair/health/$entry/check?fix=true"; then
        queued=$((queued + 1))
    else
        echo "decypharr-custom-repair: could not queue a check for $entry" >&2
        failed=$((failed + 1))
    fi
done <<< "$entries"

echo "decypharr-custom-repair: queued=$queued failed=$failed"
[ "$failed" -eq 0 ]
