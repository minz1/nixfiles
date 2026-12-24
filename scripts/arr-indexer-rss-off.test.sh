#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
export STUB_WORK="$work" PATH="$work/bin:$PATH"

echo "#!$BASH" > "$work/bin/media-api"
cat >> "$work/bin/media-api" << 'STUB'
set -euo pipefail
echo "$*" >> "$STUB_WORK/calls"
db="$STUB_WORK/$1.json"
case "$2 $3" in
    "GET indexer")
        left=$(< "$STUB_WORK/down")
        if [ "$left" -gt 0 ]; then
            echo $((left - 1)) > "$STUB_WORK/down"
            exit 1
        fi
        cat "$db"
        ;;
    "PUT indexer/bulk")
        [ "$5" = --write ] || exit 1
        [ ! -e "$STUB_WORK/refuse" ] || exit 1
        if [ ! -e "$STUB_WORK/ignore" ]; then
            jq --argjson b "$4" 'map(if .id | IN($b.ids[]) then . + ($b | del(.ids)) else . end)' "$db" > "$db.new"
            mv "$db.new" "$db"
        fi
        jq --argjson b "$4" 'map(select(.id | IN($b.ids[])))' "$db"
        ;;
    *) exit 1 ;;
esac
STUB
printf '#!%s\n' "$BASH" > "$work/bin/sleep"
chmod +x "$work/bin/media-api" "$work/bin/sleep"

fail() {
    echo "FAIL: $1" >&2
    cat "$work/out" "$work/calls" >&2
    exit 1
}
reset() {
    rm -f "$work/refuse" "$work/ignore"
    : > "$work/calls"
    echo 0 > "$work/down"
    jq -n '[["Usenet-Crawler (Prowlarr)", 40], ["NZBgeek (Prowlarr)", 24], ["Usenet-Crawler", 41], ["Knaben (Prowlarr)", 30]]
        | map({
            id: .[1], name: .[0], enableRss: true, enableAutomaticSearch: true, enableInteractiveSearch: true, priority: 25,
            fields: [{name: "apiKey", value: "REDACTED"}, {name: "rejectBlocklistedTorrentHashesWhileGrabbing", value: true}]
        })' > "$work/sonarr.json"
    cp "$work/sonarr.json" "$work/before.json"
}
run() { bash "$here/arr-indexer-rss-off.sh" sonarr Usenet-Crawler > "$work/out" 2>&1; }
puts() { grep -c ' PUT ' "$work/calls" || true; }
unchanged() { cmp -s "$work/sonarr.json" "$work/before.json"; }

reset
run || fail "turning RSS off should succeed"
grep -qxF 'sonarr PUT indexer/bulk {"ids":[40],"enableRss":false} --write' "$work/calls" || fail "wrong request"
jq -e --slurpfile before "$work/before.json" \
    '. == ($before[0] | map(if .id == 40 then .enableRss = false else . end))' "$work/sonarr.json" > /dev/null \
    || fail "something other than the RSS flag of one indexer changed"
grep -qF "RSS turned off" "$work/out" || fail "missing change message"

: > "$work/calls"
run || fail "a second run should succeed"
[ "$(puts)" -eq 0 ] || fail "a second run should write nothing"
grep -qF "RSS already off" "$work/out" || fail "missing unchanged message"

reset
jq 'map(select(.id != 40))' "$work/before.json" > "$work/sonarr.json"
cp "$work/sonarr.json" "$work/before.json"
run || fail "an absent indexer should not fail"
[ "$(puts)" -eq 0 ] || fail "an absent indexer should write nothing"
unchanged || fail "an absent indexer should change nothing"

reset
echo 3 > "$work/down"
run || fail "a slow start should be retried"
[ "$(puts)" -eq 1 ] || fail "a slow start should still end in one write"

reset
echo 1000 > "$work/down"
if run; then fail "an unreachable app should fail"; fi
[ "$(puts)" -eq 0 ] || fail "an unreachable app should not be written to"

reset
touch "$work/refuse"
if run; then fail "a refused write should fail"; fi
unchanged || fail "a refused write should change nothing"

reset
touch "$work/ignore"
if run; then fail "a write that was not kept should fail"; fi
grep -qF "RSS change was not kept" "$work/out" || fail "missing failure message"
