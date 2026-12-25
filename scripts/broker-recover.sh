#!/usr/bin/env bash
set -euo pipefail

db=${BROKER_STATE_DIR:-/var/lib/broker}/broker.db

die() {
    echo "broker-recover: $*" >&2
    exit 1
}

query() {
    if [ "$(id -u)" -eq 0 ]; then
        setpriv --reuid=broker --regid=broker --clear-groups --no-new-privs sqlite3 -bail -batch "$db" "$1"
    else
        sqlite3 -bail -batch "$db" "$1"
    fi
}

[ "$#" -eq 0 ] || die "it takes no arguments"
[ -f "$db" ] || die "there is no database at $db"
[ "$(query 'SELECT count(*) > 0 FROM generations')" = 1 ] || die "the broker has never started on this database"
systemctl cat broker.service > /dev/null || die "there is no broker.service here"

if [ "$(query 'SELECT count(*) FROM recoveries WHERE resumed_at IS NULL')" != 0 ]; then
    echo "a recovery is already open; end it at the broker's /recovery page"
    exit 0
fi

start() {
    systemctl reset-failed broker.service 2> /dev/null || true
    systemctl start broker.service
}

systemctl stop 'broker-*.socket' broker.service
trap start EXIT

query "
BEGIN IMMEDIATE;
INSERT INTO recoveries (recovery_id, generation_hash, started_at)
    SELECT 'rec_' || substr(lower(hex(randomblob(13))), 1, 26), generation_hash, unixepoch()
    FROM generations ORDER BY seq DESC LIMIT 1;
UPDATE agents SET frozen_at = unixepoch(), freeze_id = 'frz_' || substr(lower(hex(randomblob(13))), 1, 26)
    WHERE frozen_at IS NULL;
COMMIT;
"

trap - EXIT
start
echo "the broker is in recovery; agents stay frozen until you resume at its /recovery page and unfreeze them"
