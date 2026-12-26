#!/usr/bin/env bash
set -euo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export BROKER_STATE_DIR="$work/state"
mkdir -p "$work/bin" "$work/state/manifests"
printf '#!%s\necho 1000\n' "$BASH" > "$work/bin/id"
chmod +x "$work/bin/id"
PATH="$work/bin:$PATH"

fail() {
    echo "FAIL: $1" >&2
    cat "$work/said" >&2
    exit 1
}
ask() {
    rc=0
    bash "$scripts/broker-release-manifest.sh" "$@" > "$work/said" 2>&1 || rc=$?
}
refused() {
    local code=$1 reason=$2
    shift 2
    ask "$@"
    [ "$rc" -eq "$code" ] || fail "$*: exit $rc, want $code"
    grep -qF -- "$reason" "$work/said" || fail "$*: want '$reason'"
}

refused 1 "there is no database" minz-unifi-0 1
digest=$(printf envelope | sha256sum | cut -d ' ' -f 1)
sqlite3 "$work/state/broker.db" "
CREATE TABLE manifests (sha256 TEXT PRIMARY KEY, release_seq INTEGER, host TEXT);
INSERT INTO manifests VALUES ('$digest', 7, 'minz-unifi-0'), ('../broker.db', 8, 'minz-unifi-0');"
printf '{"manifest":{}}' > "$work/state/manifests/$digest"

ask minz-unifi-0 7
[ "$rc" -eq 0 ] || fail "a stored manifest was refused"
[ "$(cat "$work/said")" = "$digest"$'\n''{"manifest":{}}' ] || fail "the wrong manifest was shown"
refused 1 "release 6 has no manifest for minz-unifi-0" minz-unifi-0 6
refused 1 "release 7 has no manifest for minz-obs-0" minz-obs-0 7
refused 1 "an unexpected manifest" minz-unifi-0 8
refused 2 "usage:" "minz-unifi-0' OR '1'='1" 7
refused 2 "usage:" minz-unifi-0 "7 OR 1"
refused 2 "usage:" minz-unifi-0 07
refused 2 "usage:" minz-unifi-0

echo "broker-release-manifest: all tests passed"
