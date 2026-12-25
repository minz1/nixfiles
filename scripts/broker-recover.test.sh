#!/usr/bin/env bash
set -euo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

mkdir "$work/bin" "$work/state"
bash=$(command -v bash)
printf '#!%s\n' "$bash" | tee "$work/bin/systemctl" > "$work/bin/id"
cat >> "$work/bin/systemctl" << 'EOS'
echo "$*" >> "$SYSTEMCTL_LOG"
EOS
echo 'echo 1000' >> "$work/bin/id"
chmod +x "$work/bin/systemctl" "$work/bin/id"
export PATH="$work/bin:$PATH" SYSTEMCTL_LOG="$work/systemctl" BROKER_STATE_DIR="$work/state"
db=$work/state/broker.db

recover() {
    : > "$SYSTEMCTL_LOG"
    bash "$scripts/broker-recover.sh" "$@" > "$work/said" 2>&1
}
sql() {
    sqlite3 -bail -batch "$db" "$1"
}

recover && fail "it ran without a database"
grep -q "there is no database" "$work/said" || fail "a missing database isn't named"
[ ! -s "$SYSTEMCTL_LOG" ] || fail "it touched the broker without a database"

sql "CREATE TABLE generations (seq INTEGER PRIMARY KEY AUTOINCREMENT, generation_hash BLOB NOT NULL, started_at INTEGER NOT NULL);
     CREATE TABLE recoveries (recovery_id TEXT PRIMARY KEY, generation_hash BLOB NOT NULL, started_at INTEGER NOT NULL, resumed_at INTEGER);
     CREATE TABLE agents (id TEXT PRIMARY KEY, frozen_at INTEGER, freeze_id TEXT UNIQUE);
     CREATE TABLE requests (id TEXT PRIMARY KEY, target_hosts TEXT);
     CREATE TABLE certificates (serial TEXT PRIMARY KEY, request_id TEXT);
     CREATE TABLE accepted_target_requests (host TEXT, request_id TEXT);
     CREATE TABLE audit (seq INTEGER PRIMARY KEY, at INTEGER, event TEXT, prev_hash BLOB, hash BLOB);"

recover && fail "it ran on a database the broker never started on"
grep -q "never started" "$work/said" || fail "an unused database isn't named"
[ ! -s "$SYSTEMCTL_LOG" ] || fail "it touched the broker before its checks"

sql "INSERT INTO generations (generation_hash, started_at) VALUES (x'01', 1), (x'02', 2);
     INSERT INTO agents VALUES ('a', NULL, NULL), ('b', NULL, NULL), ('c', 5, 'frz_kept');"

recover extra && fail "it took an argument"
recover || fail "it failed: $(cat "$work/said")"
[ "$(sql "SELECT count(*) FROM recoveries WHERE resumed_at IS NULL AND generation_hash = x'02'")" = 1 ] \
    || fail "no recovery was opened on the newest generation"
[ "$(sql "SELECT count(*) FROM recoveries WHERE recovery_id GLOB 'rec_*' AND length(recovery_id) = 30")" = 1 ] \
    || fail "the recovery ID has the wrong form"
[ "$(sql "SELECT count(DISTINCT freeze_id) FROM agents WHERE frozen_at IS NOT NULL")" = 3 ] \
    || fail "not every agent is frozen under its own ID"
[ "$(sql "SELECT freeze_id FROM agents WHERE id = 'c'")" = frz_kept ] || fail "an earlier freeze was replaced"
diff "$SYSTEMCTL_LOG" - << 'EOS' || fail "the broker wasn't stopped before and started after"
cat broker.service
stop broker-*.socket broker.service
reset-failed broker.service
start broker.service
EOS

recover || fail "a second run failed"
grep -q "already open" "$work/said" || fail "a second run doesn't say the recovery is open"
[ "$(sql "SELECT count(*) FROM recoveries")" = 1 ] || fail "a second run opened another recovery"
grep -q '^stop' "$SYSTEMCTL_LOG" && fail "a second run stopped the broker"

sql "DELETE FROM recoveries;
     CREATE TRIGGER refuse BEFORE INSERT ON recoveries BEGIN SELECT RAISE(ABORT, 'refused'); END;"
recover && fail "a failed write went unnoticed"
grep -qx 'start broker.service' "$SYSTEMCTL_LOG" || fail "the broker stayed stopped after a failed write"

sql "INSERT INTO audit VALUES (1, 7, '{\"event\":\"started\"}', x'00', x'ab');
     INSERT INTO requests VALUES ('req_a', '[\"h\"]');
     INSERT INTO certificates VALUES ('12', 'req_a');
     INSERT INTO accepted_target_requests VALUES ('h', 'req_b');"
bash "$scripts/broker-audit-export.sh" > "$work/export"
jq -e '.audit == [{"seq":1,"at":7,"event":"{\"event\":\"started\"}","prev_hash":"00","hash":"ab"}]
    and .requests == [{"id":"req_a","target_hosts":"[\"h\"]"}]
    and .certificates == [{"serial":"12","request_id":"req_a"}]
    and .accepted == [{"host":"h","request_id":"req_b"}]' "$work/export" > /dev/null \
    || fail "the export is wrong: $(cat "$work/export")"

echo "broker-recover: all tests passed"
