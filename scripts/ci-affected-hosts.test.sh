#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/ci-affected-hosts.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
unset CI_LAST_SUCCESS_URL CI_BRANCH GITHUB_API_URL GITHUB_REPOSITORY GITHUB_EVENT_NAME GITHUB_TOKEN
export STUB_TMP="$tmp"

fail() {
    echo "FAIL: case $1" >&2
    cat "$tmp/err" >&2
    exit 1
}

mkdir -p "$tmp/bin" "$tmp/fixtures" "$tmp/repo"
cat > "$tmp/bin/fleet" << EOF
#!$(command -v bash)
[ "\$1" = hosts ] && printf '%s\n' a b c
EOF
cat > "$tmp/bin/nix" << EOF
#!$(command -v bash)
echo "warning: stub noise" >&2
for arg in "\$@"; do
    case "\$arg" in
        git+file://*\?rev=*) rev=\${arg##*rev=}; rev=\${rev%%#*} ;;
    esac
done
cat "$tmp/fixtures/\$rev.json"
EOF
cat > "$tmp/bin/curl" << 'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_TMP/curl.log"
case " $* " in *" -H @- "*) cat > "$STUB_TMP/header" ;; esac
[ "${STUB_CURL_RC:-0}" = 0 ] || exit "$STUB_CURL_RC"
cat "$STUB_TMP/runs.json"
EOF
sed -i "1s|.*|#!$BASH|" "$tmp/bin/curl"
chmod +x "$tmp"/bin/*
export PATH="$tmp/bin:$PATH"

cd "$tmp/repo"
git init -q
commit() {
    git -c user.name=t -c user.email=t commit -q --allow-empty -m c
    git rev-parse HEAD
}
c1=$(commit)
c2=$(commit)
c3=$(commit)
c4=$(commit)
echo '{"a":"1","b":"1"}' > "$tmp/fixtures/$c1.json"
echo '{"a":"1","b":"2","c":"1"}' > "$tmp/fixtures/$c2.json"
echo '{"a":"1","b":"2","c":"1","d":"9"}' > "$tmp/fixtures/$c3.json"

run() {
    : > "$tmp/curl.log"
    rm -f "$tmp/header"
    bash "$script" "$@" 2> "$tmp/err"
}

[ "$(run "$c1" "$c2")" = "b c" ] || fail "1: changed and new host"
[ "$(run "$c2" "$c2")" = "" ] || fail "2: no change"
for before in "" 0000000000000000000000000000000000000000 deadbeef; do
    [ "$(run "$before" "$c2")" = "a b c" ] || fail "3: fallback for '$before'"
done
[ "$(run "$c2" "$c3")" = "" ] || fail "4: host outside fleet ignored"

rc=0
out=$(run "$c2" "$c4") || rc=$?
[ "$rc" -ne 0 ] || fail "5: head eval failure exit 0"
[ -z "$out" ] || fail "5: head eval failure printed '$out'"

git checkout -q "$c3"
[ "$(run "$c2")" = "" ] || fail "6: after defaults to HEAD"
[ "$(run "$(git rev-parse --short "$c1")" "$c2")" = "b c" ] || fail "7: short sha"
[ ! -s "$tmp/curl.log" ] || fail "7: API queried outside CI"

mv "$tmp/fixtures/$c1.json" "$tmp/fixtures/moved"
[ "$(run "$c1" "$c2")" = "a b c" ] || fail "8: base eval failure"
grep -q "base eval failed" "$tmp/err" || fail "8: stderr"
mv "$tmp/fixtures/moved" "$tmp/fixtures/$c1.json"

git checkout -q "$c1"
side=$(git -c user.name=t -c user.email=t commit -q --allow-empty -m side && git rev-parse HEAD)
echo '{"a":"1","b":"2","c":"1"}' > "$tmp/fixtures/$side.json"
git checkout -q "$c3"
[ "$(run "$side" "$c2")" = "a b c" ] || fail "9: event base that is not an ancestor"
grep -q "not an ancestor" "$tmp/err" || fail "9: stderr"

ci() {
    GITHUB_EVENT_NAME=push GITHUB_API_URL=https://forge/api/v1 GITHUB_REPOSITORY=o/r run "$@"
}
row() {
    jq -nc --argjson id "$1" --arg w "$2" --arg r "$3" --arg s "$4" --arg c "$5" --arg e "${6:-push}" \
        '{id: $id, workflow_id: $w, prettyref: $r, status: $s, commit_sha: $c, event: $e}'
}
runs() { jq -s '{workflow_runs: ., total_count: length}' > "$tmp/runs.json"; }

{
    row 10 build.yaml main success "$c2" workflow_dispatch
    row 9 build.yaml main success "$c3"
    row 8 lint.yaml main success "$c2"
    row 7 build.yaml "#4" success "$c2"
    row 6 build.yaml dev success "$c2"
    row 5 build.yaml main cancelled "$c2"
    row 4 build.yaml main success "$c1"
} | runs
[ "$(ci "$c2" "$c3")" = "b c" ] || fail "10: hosts changed in a cancelled push were skipped"
[ "$(ci --outputs "$c2" "$c3")" = $'base='"$c1"$'\nhosts=b c' ] || fail "10: outputs"
grep -qF 'https://forge/api/v1/repos/o/r/actions/runs?workflow_id=build.yaml&event=push&status=success&ref=refs%2Fheads%2Fmain&limit=50' "$tmp/curl.log" || fail "10: API URL"
[ ! -e "$tmp/header" ] || fail "10: header sent without a token"

[ "$(CI_BRANCH=dev ci "$c1" "$c3")" = "" ] || fail "11: branch not taken from CI_BRANCH"
grep -qF 'ref=refs%2Fheads%2Fdev&' "$tmp/curl.log" || fail "11: branch ref filter"

{
    row 3 build.yaml main success "$c1"
    row 4 build.yaml main success "$c2"
} | runs
[ "$(ci "$c1" "$c3")" = "" ] || fail "12: newest run not picked by id"

[ "$(GITHUB_TOKEN=tok-value ci "$c1" "$c3")" = "" ] || fail "13: with token"
grep -qF 'Authorization: token tok-value' "$tmp/header" || fail "13: token header"
if grep -q tok-value "$tmp/curl.log" "$tmp/err"; then fail "13: token in arguments or output"; fi

row 4 build.yaml main success "$side" | runs
[ "$(ci "$c2" "$c3")" = "a b c" ] || fail "14: force-pushed base must build every host"
[ "$(ci --outputs "$c2" "$c3")" = $'base=\nhosts=a b c' ] || fail "14: outputs"
row 4 build.yaml main success deadbeefdeadbeefdeadbeefdeadbeefdeadbeef | runs
[ "$(ci "$c2" "$c3")" = "a b c" ] || fail "15: base missing from the checkout must build every host"

[ "$(STUB_CURL_RC=22 ci "$c2" "$c3")" = "a b c" ] || fail "16: API error must build every host"
grep -q "could not read past workflow runs; building every host" "$tmp/err" || fail "16: stderr"
[ "$(STUB_CURL_RC=22 ci "" "$c3")" = "a b c" ] || fail "17: API error without an event base"
[ "$(STUB_CURL_RC=22 ci "$side" "$c3")" = "a b c" ] || fail "18: API error with a non-ancestor event base"
for body in 'not json' '{}' '[]'; do
    echo "$body" > "$tmp/runs.json"
    [ "$(ci "$c2" "$c3")" = "a b c" ] || fail "19: body '$body'"
done
: | runs
[ "$(ci "$c2" "$c3")" = "a b c" ] || fail "20: no matching run must build every host"
grep -q "no earlier successful build found; building every host" "$tmp/err" || fail "20: stderr"

row 4 build.yaml main success "$c1" | runs
[ "$(GITHUB_EVENT_NAME=pull_request GITHUB_API_URL=https://forge/api/v1 GITHUB_REPOSITORY=o/r run "$c2" "$c3")" = "" ] || fail "21: pull request base"
[ ! -s "$tmp/curl.log" ] || fail "21: API queried for a pull request"

[ "$(CI_LAST_SUCCESS_URL=https://forge/custom run "$c2" "$c3")" = "b c" ] || fail "22: CI_LAST_SUCCESS_URL ignored"
grep -qE 'https://forge/custom$' "$tmp/curl.log" || fail "22: URL"

[ "$(GITHUB_EVENT_NAME=push run "$c2" "$c3")" = "a b c" ] || fail "23: push without API context must build every host"
grep -q "push event without Forgejo API context; building every host" "$tmp/err" || fail "23: stderr"
[ ! -s "$tmp/curl.log" ] || fail "23: API queried without URL"

echo ok
