#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/out" "$work/api"

echo "#!$BASH" > "$work/bin/curl"
cat >> "$work/bin/curl" << 'STUB'
url="${!#}"
case "$url" in
    */api/v1/version) name=version ;;
    */forgejo/releases\?*) name=releases ;;
    */security-announcements/issues\?*) name=advisories ;;
    *) exit 3 ;;
esac
echo "$url" >> "$API/requests"
[ -f "$API/$name" ] || exit 22
cat "$API/$name"
STUB
chmod +x "$work/bin/curl"

export PATH="$work/bin:$PATH" API="$work/api" TEXTFILE_DIR="$work/out"
export FORGEJO_API_URL=https://feeds.invalid/api/v1/repos/forgejo
export FORGEJO_VERSION_URL=https://git.invalid/api/v1/version
unset FORGEJO_DEPLOYED_VERSION
prom="$work/out/forgejo-advisory.prom"

fail() {
    echo "FAIL: $1" >&2
    cat "$prom" >&2
    exit 1
}
has() { grep -qxF -- "$1" "$prom" || fail "missing: $1"; }
lacks() { ! grep -qF -- "$1" "$prom" || fail "unexpected: $1"; }
run() { bash "$here/forgejo-advisory-check.sh" 2> "$work/err"; }

reset() {
    rm -f "$API"/* "$prom"
    echo '{"version":"17.0.4"}' > "$API/version"
    cat > "$API/releases" << 'JSON'
[
  {"tag_name":"v18.0.0","draft":false,"prerelease":false},
  {"tag_name":"v15.0.14","draft":false,"prerelease":false},
  {"tag_name":"v17.0.4","draft":false,"prerelease":false},
  {"tag_name":"v17.0.3","draft":false,"prerelease":false},
  {"tag_name":"v17.0.9","draft":true,"prerelease":false},
  {"tag_name":"v17.0.8","draft":false,"prerelease":true},
  {"tag_name":"v17.0.7-rc1","draft":false,"prerelease":false}
]
JSON
    cat > "$API/advisories" << 'JSON'
[
  {"number":65,"created_at":"2026-12-14T16:29:44+01:00"},
  {"number":66,"created_at":"2026-12-23T16:52:22+01:00"}
]
JSON
}
newest="$(date -d 2026-12-23T16:52:22+01:00 +%s)"

reset
before="$(date +%s)"
run
has 'forgejo_advisory_check_success 1'
has 'forgejo_update_available{deployed="17.0.4",latest="17.0.4"} 0'
has "forgejo_security_advisory_latest_timestamp $newest"
checked="$(awk '$1 == "forgejo_advisory_check_last_success_timestamp_seconds" { print $2 }' "$prom")"
[ "$checked" -ge "$before" ] || fail "last success timestamp not set"
[ "$(stat -c %a "$prom")" = 644 ] || fail "mode is not 0644"

sed -i 's/{"tag_name":"v17.0.3"/{"tag_name":"v17.0.10"/' "$API/releases"
run
has 'forgejo_update_available{deployed="17.0.4",latest="17.0.10"} 1'

echo '{"version":"v17.0.10+gitea-1.22.0"}' > "$API/version"
run
has 'forgejo_update_available{deployed="17.0.10",latest="17.0.10"} 0'

echo '{"version":"17.0.11"}' > "$API/version"
run
has 'forgejo_update_available{deployed="17.0.11",latest="17.0.10"} 0'

reset
rm "$API/version"
FORGEJO_DEPLOYED_VERSION=15.0.13 run
has 'forgejo_update_available{deployed="15.0.13",latest="15.0.14"} 1'
! grep -q '/api/v1/version' "$API/requests" || fail "version endpoint queried despite override"

reset
run
sed -i 's/^\(forgejo_advisory_check_last_success_timestamp_seconds\) .*/\1 1000/' "$prom"
rm "$API/advisories"
run
has 'forgejo_advisory_check_success 0'
has 'forgejo_advisory_check_last_success_timestamp_seconds 1000'
has 'forgejo_update_available{deployed="17.0.4",latest="17.0.4"} 0'
has "forgejo_security_advisory_latest_timestamp $newest"
grep -q 'could not read' "$work/err" || fail "failure not reported"

for case in 'version:' 'version:{"version":"unknown"}' 'version:{"version":"17.0.4\" 1"}' \
    'releases:' 'releases:[]' 'releases:{"message":"not found"}' 'releases:<html>' \
    'releases:[{"tag_name":"v15.0.14"}]' \
    'advisories:' 'advisories:[]' 'advisories:[{"created_at":"soon"}]'; do
    reset
    printf '%s' "${case#*:}" > "$API/${case%%:*}"
    run
    has 'forgejo_advisory_check_success 0'
    lacks 'forgejo_update_available'
    lacks 'forgejo_advisory_check_last_success_timestamp_seconds'
done

[ "$(find "$work/out" -type f | wc -l)" = 1 ] || fail "temporary files left behind"
echo "forgejo-advisory-check: ok"
