#!/usr/bin/env bash
set -euo pipefail

url="$VELOCITY_ALLOWLIST_URL"
file="${VELOCITY_ALLOWLIST_FILE:-/var/lib/velocity/whitelist.json}"
cert="$VELOCITY_ALLOWLIST_CERT"
key="$VELOCITY_ALLOWLIST_KEY"
ca="${VELOCITY_ALLOWLIST_CA:-/etc/ssl/internal-ca.crt}"

tmp="$(mktemp "$(dirname "$file")/.whitelist.XXXXXX")"
trap 'rm -f "$tmp"' EXIT

curl -fsS --proto '=https' --connect-timeout 10 --max-time 30 --max-filesize 1048576 \
    --cacert "$ca" --cert "$cert" --key "$key" -o "$tmp" "$url"

if ! jq -e -s '
    def uuid: test("\\A([0-9a-fA-F]{32}|[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})\\z");
    length == 1 and (.[0]
        | type == "array"
        and all(.[]; type == "object"
            and (.uuid | type == "string" and uuid)
            and (.name | type == "string")))
' "$tmp" > /dev/null; then
    echo "refusing $url: not a valid whitelist array; keeping $file" >&2
    exit 1
fi

chmod 0644 "$tmp"
if cmp -s "$tmp" "$file"; then
    exit 0
fi
mv -fT "$tmp" "$file"
echo "updated $file with $(jq length "$file") players"
