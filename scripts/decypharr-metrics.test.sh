#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/out" "$work/api"

echo "#!$BASH" > "$work/bin/curl"
cat >> "$work/bin/curl" << 'STUB'
url="${!#}"
for arg in "$@"; do
    case "$arg" in *SECRET*) exit 97 ;; esac
done
case "$url" in
    */api/repair/status) f=repair ;;
    */debug/stats) f=stats ;;
    */api/arr/reacquire/jobs) f=jobs ;;
    */api/torrents*page=*) f="torrents${url##*page=}" ;;
    *) exit 98 ;;
esac
case "$f" in torrents*) [ ! -f "$API_DIR/endless" ] || f=endless ;; esac
[ -f "$API_DIR/$f" ] || exit 22
cat "$API_DIR/$f"
STUB
chmod +x "$work/bin/curl"

export PATH="$work/bin:$PATH" API_DIR="$work/api" TEXTFILE_DIR="$work/out"
export CURL_CONFIG="$work/curl.conf" DECYPHARR_URL=http://decypharr.test
echo 'header = "Authorization: Bearer SECRET"' > "$CURL_CONFIG"
prom="$work/out/decypharr.prom"

fail() {
    echo "FAIL: $1" >&2
    cat "$prom" >&2
    exit 1
}
has() { grep -qxF -- "$1" "$prom" || fail "missing: $1"; }
lacks() { ! grep -qF -- "$1" "$prom" || fail "unexpected: $1"; }
run() { bash "$here/decypharr-metrics.sh" 2> "$work/err"; }

cat > "$API_DIR/repair" << 'JSON'
{"enabled": true, "next_run_at": "2026-12-23T06:28:41.923999191Z",
 "last_run": {"status": "completed", "completed_at": "2026-12-22T06:34:36.134966648Z",
  "stats": {"candidates": 846, "probed": 846, "healthy": 802, "broken": 43, "unknown": 1, "repaired": 25, "held": 16, "repair_failed": 0}},
 "health_counts": {"broken": 3, "healthy": 7802, "held": 16, "repairing": 2, "unsupported": 4, "stale": 5},
 "breaker": [{"provider": "usenet", "class": "usenet_segment", "state": "releasing", "since": "2026-12-21T07:08:31Z"},
             {"provider": "usenet", "class": "usenet_segment", "state": "releasing", "since": "2026-12-21T08:08:31Z"}]}
JSON
cat > "$API_DIR/stats" << 'JSON'
{"queue": {"pending": 0, "active": 1}, "active_streams": {"count": 2}, "storage": {"db_size": 31379809, "total_entries": 7962},
 "mount": {"enabled": true, "ready": true, "detail": {"cache_total_size": 5368709120, "cache_max_size": 10737418240, "cache_cache_hit_rate": 0.75}},
 "debrids": [{"profile": {"name": "realdebrid", "username": "someone", "email": "someone@example.com"}, "library": {"active_links": 390},
              "accounts": [{"disabled": false, "links_count": 283, "token_masked": "abcd"}, {"links_count": 100}]},
             {"profile": {"name": "torbox"}, "library": {"active_links": 390}, "accounts": [{"disabled": true, "links_count": 5}, {"disabled": false, "links_count": 7}]}],
 "usenet": {"pool": {"active": 0, "idle": 24, "max_connections": 40}}}
JSON
echo '{"torrents": [{"state": "pausedUP"}, {"state": "error"}], "has_next": true}' > "$API_DIR/torrents1"
echo '{"torrents": [{"state": "pausedUP"}], "has_next": false}' > "$API_DIR/torrents2"
echo '[{"id": "a", "status": "searching"}, {"id": "b", "status": "failed"}, {"id": "c", "status": "failed"}, {"id": "d"}]' > "$API_DIR/jobs"
cp -r "$API_DIR" "$work/good"

run
has 'decypharr_metrics_scrape_success 1'
has 'decypharr_repair_enabled 1'
has 'decypharr_repair_health{state="healthy"} 7802'
has 'decypharr_repair_health{state="broken"} 3'
has 'decypharr_repair_health{state="held"} 16'
has 'decypharr_repair_health{state="unknown"} 0'
has 'decypharr_repair_health{state="repairing"} 2'
has 'decypharr_repair_health{state="unsupported"} 4'
has 'decypharr_repair_health{state="stale"} 5'
has 'decypharr_repair_next_run_seconds 1798007321'
has 'decypharr_repair_last_run_completed_seconds 1797921276'
has 'decypharr_repair_last_run_stat{stat="repaired"} 25'
has 'decypharr_repair_breaker_active{provider="usenet",class="usenet_segment",state="releasing"} 1'
has 'decypharr_repair_breaker_count 2'
has 'decypharr_queue{state="active"} 1'
has 'decypharr_active_streams 2'
has 'decypharr_mount_ready 1'
has 'decypharr_debrid_accounts{debrid="torbox",disabled="true"} 1'
has 'decypharr_debrid_accounts{debrid="realdebrid",disabled="true"} 0'
has 'decypharr_debrid_active_links{debrid="realdebrid"} 383'
has 'decypharr_debrid_active_links{debrid="torbox"} 7'
has 'decypharr_usenet_pool_connections{state="max"} 40'
has 'decypharr_vfs_cache_bytes 5368709120'
has 'decypharr_vfs_cache_max_bytes 10737418240'
has 'decypharr_vfs_cache_hit_ratio 0.75'
has 'decypharr_reacquire_jobs{status="searching"} 1'
has 'decypharr_reacquire_jobs{status="failed"} 2'
has 'decypharr_reacquire_jobs{status="unknown"} 1'
has 'decypharr_storage_entries 7962'
has 'decypharr_storage_db_bytes 31379809'
has 'decypharr_torrents{state="pausedUP"} 2'
has 'decypharr_torrents{state="error"} 1'
lacks someone
lacks abcd
[ "$(stat -c %a "$prom")" = 644 ] || fail "mode is not 0644"
[ "$(grep -v '^#' "$prom" | sed 's/ [^ ]*$//' | sort | uniq -d | wc -l)" = 0 ] || fail "duplicate series"

echo '{"enabled": false, "next_run_at": null, "last_run": null, "health_counts": {}, "breaker": null}' > "$API_DIR/repair"
echo '[]' > "$API_DIR/torrents1"
echo '[]' > "$API_DIR/jobs"
jq '.mount = {enabled: true, ready: false, detail: {state: "failed"}}' "$work/good/stats" > "$API_DIR/stats"
run
has 'decypharr_metrics_scrape_success 1'
has 'decypharr_repair_enabled 0'
has 'decypharr_repair_next_run_seconds 0'
has 'decypharr_repair_last_run_completed_seconds 0'
has 'decypharr_repair_breaker_count 0'
lacks 'decypharr_repair_last_run_stat{'
lacks 'decypharr_torrents{'
lacks 'decypharr_reacquire_jobs{'
has 'decypharr_mount_ready 0'
lacks 'decypharr_vfs_cache_bytes 5'

rm "$API_DIR/stats"
run
has 'decypharr_metrics_scrape_success 0'
has 'decypharr_repair_enabled 0'
lacks 'decypharr_queue'

restore() { cp "$work/good/"* "$API_DIR/"; }
rejects() {
    local file="$1" body="$2" gone="$3" kept="$4"
    restore
    printf '%s\n' "$body" > "$API_DIR/$file"
    run
    has 'decypharr_metrics_scrape_success 0'
    lacks "$gone"
    has "$kept"
}

for body in '<html>login</html>' null '{}' '[]' ''; do
    rejects stats "$body" decypharr_queue 'decypharr_repair_enabled 1'
    rejects repair "$body" decypharr_repair_ 'decypharr_queue{state="active"} 1'
done
for body in '<html>login</html>' null '{}' '"x"' ''; do
    rejects jobs "$body" decypharr_reacquire_jobs 'decypharr_queue{state="active"} 1'
    rejects torrents1 "$body" decypharr_torrents 'decypharr_queue{state="active"} 1'
    rejects torrents2 "$body" decypharr_torrents 'decypharr_queue{state="active"} 1'
done

restore
echo '{"jobs": [{"status": "ready"}]}' > "$API_DIR/jobs"
run
has 'decypharr_metrics_scrape_success 1'
has 'decypharr_reacquire_jobs{status="ready"} 1'

rejects torrents1 '{"torrents": [{"state": "pausedUP"}], "has_next": "true"}' decypharr_torrents 'decypharr_queue{state="active"} 1'
rejects torrents1 '{"torrents": [{"state": "pausedUP"}]}' decypharr_torrents 'decypharr_queue{state="active"} 1'
rejects endless '{"torrents": [{"state": "pausedUP"}], "has_next": true}' decypharr_torrents 'decypharr_queue{state="active"} 1'
grep -q 'more than 50 pages' "$work/err" || fail "page limit not reported"

[ "$(find "$work/out" -type f | wc -l)" = 1 ] || fail "temporary files left behind"
echo "decypharr-metrics: ok"
