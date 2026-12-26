#!/usr/bin/env bash
set -euo pipefail

state=${BROKER_STATE_DIR:-/var/lib/broker}

die() {
    echo "broker-release-manifest: $*" >&2
    exit 1
}

if [ "$#" -ne 2 ] || ! [[ $1 =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ && $2 =~ ^[1-9][0-9]{0,14}$ ]]; then
    echo "usage: broker-release-manifest <host> <release number>" >&2
    exit 2
fi
[ -f "$state/broker.db" ] || die "there is no database at $state/broker.db"

reader=()
if [ "$(id -u)" -eq 0 ]; then
    reader=(setpriv --reuid=broker --regid=broker --clear-groups --no-new-privs)
fi

digest=$("${reader[@]}" sqlite3 -bail -batch -readonly "$state/broker.db" \
    "SELECT sha256 FROM manifests WHERE host = '$1' AND release_seq = $2")
[ -n "$digest" ] || die "release $2 has no manifest for $1"
[[ $digest =~ ^[0-9a-f]{64}$ ]] || die "the database names an unexpected manifest"
echo "$digest"
"${reader[@]}" cat "$state/manifests/$digest"
