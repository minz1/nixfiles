#!/usr/bin/env bash
set -euo pipefail

db=${BROKER_STATE_DIR:-/var/lib/broker}/broker.db

[ -f "$db" ] || {
    echo "broker-audit-export: there is no database at $db" >&2
    exit 1
}

reader=()
if [ "$(id -u)" -eq 0 ]; then
    reader=(setpriv --reuid=broker --regid=broker --clear-groups --no-new-privs)
fi

"${reader[@]}" sqlite3 -bail -batch -readonly "$db" "
SELECT json_object(
    'audit', json((SELECT json_group_array(json_object(
        'seq', seq, 'at', at, 'event', event, 'prev_hash', lower(hex(prev_hash)), 'hash', lower(hex(hash))))
        FROM (SELECT * FROM audit ORDER BY seq))),
    'requests', json((SELECT json_group_array(json_object('id', id, 'target_hosts', target_hosts)) FROM requests)),
    'certificates', json((SELECT json_group_array(json_object('serial', serial, 'request_id', request_id))
        FROM certificates)),
    'accepted', json((SELECT json_group_array(json_object('host', host, 'request_id', request_id))
        FROM accepted_target_requests))
);
"
