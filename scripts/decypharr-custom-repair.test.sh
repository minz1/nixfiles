#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/tv" "$work/movies"

echo "#!$BASH" > "$work/bin/curl"
cat >> "$work/bin/curl" << 'STUB'
url="${!#}"
for arg in "$@"; do
    case "$arg" in *SECRET*) exit 97 ;; esac
done
echo "$url" >> "$CALLS"
case "$url" in */Gone/check*) exit 22 ;; esac
STUB
printf '#!%s\n' "$BASH" > "$work/bin/sleep"
chmod +x "$work/bin/curl" "$work/bin/sleep"

export PATH="$work/bin:$PATH" CALLS="$work/calls"
export CURL_CONFIG="$work/curl.conf" DECYPHARR_URL=http://decypharr.test
export DECYPHARR_ALL_DIR="$work/mnt/__all__"
echo 'header = "Authorization: Bearer SECRET"' > "$CURL_CONFIG"
: > "$CALLS"

fail() {
    echo "FAIL: $1" >&2
    cat "$work/out" "$CALLS" >&2
    exit 1
}
run() { bash "$here/decypharr-custom-repair.sh" "$work/tv" "$work/movies" > "$work/out" 2>&1; }

run || fail "an empty library should succeed"
[ ! -s "$CALLS" ] || fail "an empty library should make no request"

release='[One Pace][1-7] Romance Dawn 100%'
mkdir -p "$DECYPHARR_ALL_DIR/$release" "$work/tv/One Pace/Season 01" "$work/downloads"
touch "$DECYPHARR_ALL_DIR/$release/01.mkv" "$work/tv/One Pace/tvshow.nfo"
ln -s "$DECYPHARR_ALL_DIR/$release/01.mkv" "$work/tv/One Pace/Season 01/01.mkv"
ln -s "$DECYPHARR_ALL_DIR/$release/02.mkv" "$work/tv/One Pace/Season 01/02.mkv"
ln -s "$DECYPHARR_ALL_DIR/Vanished/film.mkv" "$work/downloads/film.mkv"
ln -s "$work/downloads/film.mkv" "$work/movies/film.mkv"
ln -s "$work/tv/One Pace/tvshow.nfo" "$work/movies/elsewhere.nfo"

run || fail "queueing should succeed"
expected="$DECYPHARR_URL/api/repair/health/Vanished/check?fix=true
$DECYPHARR_URL/api/repair/health/%5BOne%20Pace%5D%5B1-7%5D%20Romance%20Dawn%20100%25/check?fix=true"
[ "$(sort "$CALLS")" = "$(sort <<< "$expected")" ] || fail "wrong requests"

: > "$CALLS"
ln -s "$DECYPHARR_ALL_DIR/Gone/a.mkv" "$work/tv/a.mkv"
if run; then fail "a refused check should fail the run"; fi
[ "$(wc -l < "$CALLS")" -eq 3 ] || fail "a refused check should not stop the others"
grep -qxF "decypharr-custom-repair: queued=2 failed=1" "$work/out" || fail "wrong summary"

: > "$CALLS"
if bash "$here/decypharr-custom-repair.sh" "$work/absent" > "$work/out" 2>&1; then
    fail "a missing library root should fail"
fi

echo "decypharr-custom-repair tests passed"
