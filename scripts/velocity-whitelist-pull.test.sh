#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/state" "$work/api"

echo "#!$BASH" > "$work/bin/curl"
cat >> "$work/bin/curl" << 'STUB'
printf '%s\n' "$*" > "$API/arguments"
out=
while [ "$#" -gt 0 ]; do
    if [ "$1" = -o ]; then
        out="$2"
    fi
    shift
done
if [ -f "$API/partial" ]; then
    cat "$API/partial" > "$out"
    exit 18
fi
[ -f "$API/body" ] || exit 22
cat "$API/body" > "$out"
STUB
chmod +x "$work/bin/curl"

export PATH="$work/bin:$PATH" API="$work/api"
export VELOCITY_ALLOWLIST_URL=https://10.0.0.1:443/whitelist.json
export VELOCITY_ALLOWLIST_FILE="$work/state/whitelist.json"
export VELOCITY_ALLOWLIST_CERT="$work/cert.pem"
export VELOCITY_ALLOWLIST_KEY="$work/key.pem"
export VELOCITY_ALLOWLIST_CA="$work/ca.crt"
file="$VELOCITY_ALLOWLIST_FILE"

good='[{"uuid":"069a79f4-44e9-4726-a5be-fca90e38aaf5","name":"alice"}]'
next='[{"uuid":"853C80EF3C3749FDAA49938B674ADAE6","name":"bob"}]'

fail() {
    echo "FAIL: $1" >&2
    cat "$work/err" >&2
    exit 1
}
run() { bash "$here/velocity-whitelist-pull.sh" > "$work/out" 2> "$work/err"; }
serve() {
    rm -f "$API"/*
    printf '%s' "$1" > "$API/body"
}
holds() { [ "$(cat "$file")" = "$1" ] || fail "$2"; }
clean() { [ "$(find "$work/state" -name '.whitelist.*' | wc -l)" = 0 ] || fail "temp file left behind"; }

serve "$good"
run || fail "first pull failed"
holds "$good" "first pull not written"
[ "$(stat -c %a "$file")" = 644 ] || fail "mode is not 0644"
grep -qF -- "--cacert $work/ca.crt --cert $work/cert.pem --key $work/key.pem" "$API/arguments" || fail "mtls arguments missing"
clean

inode="$(stat -c %i "$file")"
run || fail "unchanged pull failed"
[ "$(stat -c %i "$file")" = "$inode" ] || fail "unchanged list was swapped"
clean

serve "$next"
run || fail "update failed"
holds "$next" "update not written"
[ "$(stat -c %i "$file")" != "$inode" ] || fail "update was not an atomic replace"

serve '[]'
run || fail "empty whitelist update failed"
holds '[]' "empty whitelist not written"
clean

serve "$next"
run || fail "restore populated list failed"
holds "$next" "populated list not restored"

uuid=069a79f4-44e9-4726-a5be-fca90e38aaf5
bad=(
    ''
    '{}'
    'null'
    '<html>502</html>'
    '[{"uuid":'
    '[1]'
    "[{\"uuid\":\"$uuid\"}]"
    '[{"uuid":5,"name":"a"}]'
    '[{"uuid":"not-a-uuid","name":"a"}]'
    "[{\"uuid\":\"$uuid\\n\",\"name\":\"a\"}]"
    "$good$good"
    "[] $good"
)
for body in "${bad[@]}"; do
    serve "$body"
    if run; then
        fail "accepted: $body"
    fi
    holds "$next" "replaced by: $body"
    clean
done

rm -f "$API"/*
if run; then
    fail "fetch failure reported success"
fi
holds "$next" "replaced after failed fetch"
clean

printf '%s' "$good" > "$API/partial"
if run; then
    fail "truncated transfer reported success"
fi
holds "$next" "replaced after truncated transfer"
clean

rm -f "$file"
serve '{}'
if run; then
    fail "invalid payload accepted with no previous file"
fi
[ ! -e "$file" ] || fail "file created from invalid payload"

serve '[]'
run || fail "empty list failed with no previous file"
holds '[]' "empty list not written on fresh start"
clean

echo "velocity-whitelist-pull tests passed"
