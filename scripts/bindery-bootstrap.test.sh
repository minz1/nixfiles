#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/bindery-bootstrap.sh"
work="$(mktemp -d)"
stub_pid=""
cleanup() {
    if [ -n "$stub_pid" ]; then kill "$stub_pid" 2> /dev/null || true; fi
    rm -rf "$work"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

[ -f "$script" ] || fail "missing $script"

state="$work/state"
mkdir -p "$state/settings" "$work/www/cgi-bin" "$work/bin" "$work/secrets" "$work/fp" "$work/ready"
for c in providers prowlarr downloadclient rootfolder notification; do echo '[]' > "$state/$c.json"; done
echo local-only > "$state/mode"
: > "$state/log"
: > "$state/fail"
: > "$state/ignore"
echo null > "$state/oidc_status.json"
echo ok > "$state/oidc_reload"
: > "$state/oidc_queue"
echo 0 > "$state/oidc_delay_next"

bash_bin=$(command -v bash)
{
    printf '#!%s\n' "$bash_bin"
    cat << 'CGI'
set -euo pipefail
s=$STUB_STATE
m=$REQUEST_METHOD
p=$PATH_INFO
body=$(cat)
reply() {
    printf 'Status: %s\r\nContent-Type: application/json\r\n\r\n%s\n' "$1" "$2"
    exit 0
}
if [ "$p" = /api/v1/health ]; then reply 200 '{"status":"ok"}'; fi
echo "$m $p" >> "$s/log"
[ "${HTTP_X_API_KEY:-}" = "$(cat "$s/apikey")" ] || reply 401 '{"error":"unauthorized"}'
if grep -qxF "$m $p" "$s/fail"; then reply 502 '{"error":"injected"}'; fi
if grep -qxF "$m $p" "$s/ignore"; then reply 200 '{}'; fi
blank='map(if has("apiKey") then .apiKeyConfigured = (.apiKey != "") | .apiKey = "" else . end
    | if has("password") then .passwordConfigured = (.password != "") | .password = "" else . end)'
coll() { cat "$s/$1.json"; }
save() { cat > "$s/$1.json.tmp" && mv "$s/$1.json.tmp" "$s/$1.json"; }
case "$m $p" in
    "GET /api/v1/auth/config")
        reply 200 "$(jq -nc --arg m "$(cat "$s/mode")" '{mode: $m, apiKey: "BODY-LEAK-MARKER", username: ""}')" ;;
    "PUT /api/v1/auth/mode")
        jq -r .mode <<< "$body" > "$s/mode"
        reply 200 '{"mode":"enabled"}' ;;
    "GET /api/v1/auth/oidc/providers")
        : > "$s/oidc_queue.new"
        while IFS=$'\t' read -r c j; do
            if [ "$c" -le 0 ]; then
                printf '%s\n' "$j" > "$s/oidc_status.json"
            else
                printf '%s\t%s\n' $((c - 1)) "$j" >> "$s/oidc_queue.new"
            fi
        done < "$s/oidc_queue"
        mv "$s/oidc_queue.new" "$s/oidc_queue"
        st=$(cat "$s/oidc_status.json")
        alter=false
        if [ -f "$s/alter_provider" ]; then alter=true; fi
        reply 200 "$(coll providers | jq -c --argjson st "$st" --argjson a "$alter" 'map(del(.client_secret)
            + (if $st == null then {} else {status: $st} end) + (if $a then {name: "altered"} else {} end))')" ;;
    "PUT /api/v1/auth/oidc/providers")
        new=$(jq -c --slurpfile e "$s/providers.json" 'map(. as $p | (first($e[0][] | select(.id == $p.id)) // {}) as $prev
            | if ($p.client_secret // "") == "" then .client_secret = $prev.client_secret else . end)' <<< "$body")
        if jq -e 'any(.[]; (.client_secret // "") == "")' <<< "$new" > /dev/null; then
            reply 400 '{"error":"client_secret required for new provider"}'
        fi
        save providers <<< "$new"
        if [ "$(cat "$s/oidc_reload")" = fail ]; then
            result=$(jq -nc --arg t "t-$RANDOM$RANDOM" '{state: "failed", last_error: "discovery failed", last_attempt: $t}')
        else
            result='{"state":"ok"}'
        fi
        n=$(cat "$s/oidc_delay_next")
        if [ "$n" -gt 0 ]; then
            printf '%s\t%s\n' "$n" "$result" >> "$s/oidc_queue"
        else
            printf '%s\n' "$result" > "$s/oidc_status.json"
        fi
        reply 200 '{"ok":true}' ;;
    "GET /api/v1/prowlarr" | "GET /api/v1/downloadclient")
        reply 200 "$(coll "${p##*/}" | jq -c "$blank")" ;;
    "GET /api/v1/rootfolder" | "GET /api/v1/notification")
        reply 200 "$(coll "${p##*/}")" ;;
    "POST /api/v1/prowlarr" | "POST /api/v1/downloadclient" | "POST /api/v1/rootfolder" | "POST /api/v1/notification")
        c=${p##*/}
        new=$(jq -c --argjson b "$body" '($b + {id: (length + 1)}) as $n | . + [$n]' "$s/$c.json")
        save "$c" <<< "$new"
        reply 201 "$(jq -c "last | [.] | $blank | first" <<< "$new")" ;;
    "PUT /api/v1/prowlarr/"* | "PUT /api/v1/downloadclient/"*)
        c=${p#/api/v1/}
        c=${c%%/*}
        i=${p##*/}
        new=$(jq -c --argjson b "$body" --argjson i "$i" 'map(if .id == $i
            then . + ($b | with_entries(select((.key == "apiKey" or .key == "password") and .value == "" | not)))
            else . end)' "$s/$c.json")
        save "$c" <<< "$new"
        reply 200 '{}' ;;
    "PUT /api/v1/notification/"*)
        i=${p##*/}
        new=$(jq -c --argjson b "$body" --argjson i "$i" 'map(if .id == $i then $b + {id: $i} else . end)' "$s/notification.json")
        save notification <<< "$new"
        reply 200 '{}' ;;
    "POST /api/v1/prowlarr/"*/sync)
        reply 200 '{"added":0,"updated":0,"removed":0}' ;;
    "POST /api/v1/downloadclient/"*/test)
        reply 200 '{"message":"Connection verified"}' ;;
    "GET /api/v1/setting/"*)
        k=${p##*/}
        [ -f "$s/settings/$k" ] || reply 404 '{"error":"setting not found"}'
        reply 200 "$(jq -nc --arg k "$k" --rawfile v "$s/settings/$k" '{key: $k, value: $v}')" ;;
    "PUT /api/v1/setting/"*)
        jq -j .value <<< "$body" > "$s/settings/${p##*/}"
        reply 200 '{}' ;;
esac
reply 404 '{"error":"not found"}'
CGI
} > "$work/www/cgi-bin/b"
chmod +x "$work/www/cgi-bin/b"

real_curl=$(command -v curl)
for t in curl jq base64 sha256sum; do
    real=$(command -v "$t")
    printf '#!%s\nprintf "%%s\\0" %s "$@" >> %q\nprintf "\\n" >> %q\nexec %q "$@"\n' \
        "$bash_bin" "$t" "$work/argv" "$work/argv" "$real" > "$work/bin/$t"
    chmod +x "$work/bin/$t"
done

echo inv-0 > "$state/invocation"
: > "$work/systemctl"
cat > "$work/systemctl-stub" << STUB
#!$bash_bin
echo "\$*" >> "$work/systemctl"
case "\$*" in
    "show -p InvocationID --value bindery.service") cat "$state/invocation" ;;
    "restart --no-block bindery.service")
        [ -e "$state/restart_fails" ] && exit 1
        [ -e "$state/restart_noop" ] && exit 0
        echo "inv-\$RANDOM\$RANDOM" > "$state/invocation"
        : > "$state/oidc_queue"
        if [ "\$(cat "$state/oidc_reload")" = fail ]; then
            echo '{"state":"failed","last_error":"discovery failed","last_attempt":"fresh"}' > "$state/oidc_status.json"
        else
            echo '{"state":"ok"}' > "$state/oidc_status.json"
        fi
        ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$work/systemctl-stub"
export SYSTEMCTL="$work/systemctl-stub"
pending="$work/ready/bindery.pending"
restarted() { grep -qxF "restart --no-block bindery.service" "$work/systemctl"; }

port=18787
STUB_STATE="$state" busybox httpd -f -p "127.0.0.1:$port" -h "$work/www" &
stub_pid=$!
until "$real_curl" -s -o /dev/null "http://127.0.0.1:$port/cgi-bin/b/api/v1/health"; do sleep 0.1; done

api_key='k3y-"q\b-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
oidc1='oidc "s3cret" 1'
oidc2=oidc-second-SECRET
prowlarr_key=prowlarr-KEY-ffffffffffffffff
token1=decypharr-TOKEN-one-1111
token2=decypharr-TOKEN-two-2222
ntfy_pw=ntfy-PASSWORD-xyz
oidc3=oidc-third-SECRET
oidc4=oidc-fourth-SECRET
oidc5=oidc-fifth-SECRET
oidc6=oidc-sixth-SECRET
oidc7=oidc-seventh-SECRET
prowlarr_key2=prowlarr-KEY2-eeeeeeeeeeee
ntfy_pw2=ntfy-PASSWORD2-abc
ntfy_b64=$(printf 'bindery:%s' "$ntfy_pw" | base64 -w0)
ntfy_b64_2=$(printf 'bindery:%s' "$ntfy_pw2" | base64 -w0)
inject_lf=$(printf 'KEYLF-abc\nX-Injected: 1')
inject_cr=$(printf 'KEYCR-abc\r\nX-Injected: 1')
printf '%s' "$api_key" > "$state/apikey"
printf '%s\n' "$api_key" > "$work/secrets/api"
printf '%s' "$oidc1" > "$work/secrets/oidc"
printf '%s' "$prowlarr_key" > "$work/secrets/prowlarr"
printf '%s' "$token1" > "$work/secrets/decypharr"
printf '%s' "$ntfy_pw" > "$work/secrets/ntfy"

export BINDERY_URL="http://127.0.0.1:$port/cgi-bin/b"
export API_KEY_FILE="$work/secrets/api" OIDC_SECRET_FILE="$work/secrets/oidc"
export OIDC_ISSUER=https://auth.example.invalid/application/o/bindery/ OIDC_CLIENT_ID=bindery-client
export PROWLARR_URL=http://127.0.0.1:9696/prowlarr PROWLARR_KEY_FILE="$work/secrets/prowlarr"
export DECYPHARR_HOST=127.0.0.1 DECYPHARR_PORT=8282 DECYPHARR_TOKEN_FILE="$work/secrets/decypharr"
export NTFY_URL=https://ntfy.example.invalid NTFY_TOPIC=books-requests NTFY_USER=bindery
export NTFY_PASSWORD_FILE="$work/secrets/ntfy"
export FINGERPRINT_DIR="$work/fp" READY_DIR="$work/ready"
marker="$READY_DIR/bindery"

run() {
    : > "$state/log"
    : > "$work/systemctl"
    local rc=0
    PATH="$work/bin:$PATH" bash "$script" > "$work/out" 2>&1 || rc=$?
    cat "$work/out" >> "$work/allout"
    return "$rc"
}
ok() { run || fail "$1: exit $? $(cat "$work/out")"; }
writes() { grep -v "^GET " "$state/log" | LC_ALL=C sort | tr '\n' ';' || true; }
expect_writes() {
    local got
    got=$(writes)
    [ "$got" = "$2" ] || fail "$1: writes were '$got', want '$2'"
}
st() { jq -r "$2" "$state/$1.json"; }

ok "1 fresh"
[ -f "$marker" ] || fail "1: no marker after one run"
[ "$(cat "$state/mode")" = enabled ] || fail "1: auth mode"
[ "$(st providers '.[0].client_secret')" = "$oidc1" ] || fail "1: oidc secret"
[ "$(st providers '.[0].allowed_groups | join(",")')" = book-users,arr-admins ] || fail "1: allowed_groups"
[ "$(st providers '.[0].issuer')" = "$OIDC_ISSUER" ] || fail "1: issuer"
[ "$(st providers 'length')" = 1 ] || fail "1: provider count"
[ "$(st prowlarr '.[0] | [.url, .apiKey, .syncOnStartup, .enabled] | join(" ")')" = \
    "$PROWLARR_URL $prowlarr_key true true" ] || fail "1: prowlarr"
[ "$(st downloadclient '.[] | select(.name == "decypharr-qbit") | [.type, .host, .port, .password, .category, .enabled, .removeOnImport] | join(" ")')" = \
    "qbittorrent 127.0.0.1 8282 $token1 bindery true true" ] || fail "1: qbit client"
[ "$(st downloadclient '.[] | select(.name == "decypharr-sab") | [.type, .host, .port, .apiKey, .urlBase, .category, .enabled, .removeOnImport] | join(" ")')" = \
    "sabnzbd 127.0.0.1 8282 $token1 /sabnzbd bindery true true" ] || fail "1: sab client"
declared=(import.mode=copy import.audiobook.mode=copy requests.auto_approve_default=true requests.max_pending_per_user=25
    author.monitor_on_book_add=true search.interval=12h import.ebook.content_check=block import.audiobook.content_check=block
    requests.removal_self_service=false requests.removal_self_service_delete_files=false)
for kv in "${declared[@]}"; do
    [ "$(cat "$state/settings/${kv%%=*}")" = "${kv#*=}" ] || fail "1: setting $kv"
done
[ "$(st rootfolder '[.[].path] | join(",")')" = /data/books/ebooks,/data/books/audiobooks ] || fail "1: root folders"
[ "$(st notification '.[0] | [.url, .topic, .enabled, .onRequestCreated, .onGrab, (.headers | fromjson | .Authorization)] | join(" ")')" = \
    "$NTFY_URL books-requests true true false Basic $ntfy_b64" ] || fail "1: ntfy notification"
grep -qx 'POST /api/v1/downloadclient/1/test' "$state/log" || fail "1: qbit not tested"
grep -qx 'POST /api/v1/downloadclient/2/test' "$state/log" || fail "1: sab not tested"
[ "$(stat -c %a "$FINGERPRINT_DIR/bindery.sha256")" = 600 ] || fail "1: fingerprint file mode"
[ "$(stat -c %a "$marker")" = 644 ] || fail "1: marker mode"

ok "2 no change"
[ -f "$marker" ] || fail "2: no marker"
expect_writes "2" "POST /api/v1/prowlarr/1/sync;"

printf '%s' "$token2" > "$DECYPHARR_TOKEN_FILE"
ok "3 rotated decypharr token"
expect_writes "3" "POST /api/v1/downloadclient/1/test;POST /api/v1/downloadclient/2/test;POST /api/v1/prowlarr/1/sync;PUT /api/v1/downloadclient/1;PUT /api/v1/downloadclient/2;"
[ "$(st downloadclient '[.[] | .password // .apiKey] | join(" ")')" = "$token2 $token2" ] || fail "3: token not rotated"
[ -f "$marker" ] || fail "3: no marker"

printf '%s' "$oidc2" > "$OIDC_SECRET_FILE"
ok "4 rotated oidc secret"
expect_writes "4" "POST /api/v1/prowlarr/1/sync;PUT /api/v1/auth/oidc/providers;"
[ "$(st providers '.[0].client_secret')" = "$oidc2" ] || fail "4: oidc secret not rotated"
[ -f "$marker" ] && fail "4: marker before bindery restarted for the new provider"
restarted || fail "4: no restart requested"
[ -f "$pending" ] || fail "4: no pending file"

printf move > "$state/settings/import.mode"
ok "5 settings drift"
expect_writes "5" "POST /api/v1/prowlarr/1/sync;PUT /api/v1/setting/import.mode;"
[ -f "$marker" ] || fail "5: settings change did not publish the marker in one run"

printf move > "$state/settings/import.mode"
echo 'PUT /api/v1/setting/import.mode' > "$state/fail"
if run; then fail "6: exit 0 on HTTP 502"; fi
[ -f "$marker" ] && fail "6: marker left after a failed run"
grep -q 'PUT /api/v1/setting/import.mode returned HTTP 502' "$work/out" || fail "6: no error line: $(cat "$work/out")"

printf '%s' "$token1" > "$DECYPHARR_TOKEN_FILE"
echo 'POST /api/v1/downloadclient/1/test' > "$state/fail"
if run; then fail "7: exit 0 on failed client test"; fi
[ -f "$marker" ] && fail "7: marker after failed client test"
: > "$state/fail"
ok "7b retry after failed test"
grep -qx 'PUT /api/v1/downloadclient/1' "$state/log" || fail "7b: client not rewritten after a failed test"
[ -f "$marker" ] || fail "7b: no marker"

printf '%s' wrong-key > "$state/apikey"
if run; then fail "8: exit 0 with a rejected API key"; fi
[ -f "$marker" ] && fail "8: marker with a rejected API key"
printf '%s' "$api_key" > "$state/apikey"
ok "8b"

echo 'POST /api/v1/prowlarr/1/sync' > "$state/fail"
ok "10 failed prowlarr sync is operational"
[ -f "$marker" ] || fail "10: no marker after a failed sync"
grep -q 'warning: Prowlarr sync returned HTTP 502' "$work/out" || fail "10: no warning line"
: > "$state/fail"

echo '[]' > "$state/providers.json"
echo null > "$state/oidc_status.json"
echo 3 > "$state/oidc_delay_next"
printf '%s' "$oidc3" > "$OIDC_SECRET_FILE"
ok "11 delayed oidc reload"
echo 0 > "$state/oidc_delay_next"
[ "$(grep -cx 'GET /api/v1/auth/oidc/providers' "$state/log")" -ge 6 ] || fail "11: did not poll through the reload"
[ "$(st providers '.[0].client_secret')" = "$oidc3" ] || fail "11: oidc secret"
[ -f "$marker" ] || fail "11: no marker"

echo 2 > "$state/oidc_delay_next"
echo fail > "$state/oidc_reload"
printf '%s' "$oidc4" > "$OIDC_SECRET_FILE"
ok "12 loaded provider replaced by one that fails after a delay"
echo 0 > "$state/oidc_delay_next"
[ -f "$marker" ] && fail "12: marker while the old provider still reports ok"
restarted || fail "12: no restart requested"
if run; then fail "12b: exit 0 while the restarted provider fails"; fi
[ -f "$marker" ] && fail "12b: marker while the restarted provider fails"
[ -f "$pending" ] && fail "12b: pending kept after a confirmed restart"
if run; then fail "12c: exit 0 while discovery still fails"; fi
[ -f "$marker" ] && fail "12c: marker while discovery still fails"
echo ok > "$state/oidc_reload"
ok "12d discovery back"
grep -qx 'PUT /api/v1/auth/oidc/providers' "$state/log" || fail "12d: failed provider not reloaded"
[ -f "$marker" ] || fail "12d: no marker"

fp_before=$(grep '^oidc ' "$FINGERPRINT_DIR/bindery.sha256")
echo '[]' > "$state/providers.json"
echo null > "$state/oidc_status.json"
echo fail > "$state/oidc_reload"
if run; then fail "12e: exit 0 when a new provider fails to load"; fi
[ -f "$marker" ] && fail "12e: marker when a new provider fails to load"
grep -q 'OIDC provider authentik failed to load' "$work/out" || fail "12e: no failure line: $(cat "$work/out")"
[ "$(grep '^oidc ' "$FINGERPRINT_DIR/bindery.sha256")" = "$fp_before" ] || fail "12e: oidc fingerprint stored after a failed load"
echo ok > "$state/oidc_reload"
ok "12f"
[ -f "$marker" ] || fail "12f: no marker"

printf move > "$state/settings/import.mode"
echo 'PUT /api/v1/setting/import.mode' > "$state/ignore"
if run; then fail "13: exit 0 when a setting write is ignored"; fi
[ -f "$marker" ] && fail "13: marker after verify drift"
grep -q 'still differs' "$work/out" || fail "13: no drift line: $(cat "$work/out")"
: > "$state/ignore"
ok "13b"
touch "$state/alter_provider"
if run; then fail "13c: exit 0 when the provider reads back altered"; fi
[ -f "$marker" ] && fail "13c: marker after provider drift"
grep -q 'OIDC provider authentik still differs' "$work/out" || fail "13c: no drift line: $(cat "$work/out")"
rm "$state/alter_provider"
ok "13d"
[ -f "$marker" ] && fail "13d: marker while the restart for the provider change is pending"
restarted || fail "13d: restart not requested again"
ok "13e"
[ -f "$marker" ] || fail "13e: no marker after the restart"

stale_failed='{"state":"failed","last_error":"discovery failed","last_attempt":"2026-01-01T00:00:00Z"}'
echo "$stale_failed" > "$state/oidc_status.json"
ok "18 restart with discovery down, reload ok"
grep -qx 'PUT /api/v1/auth/oidc/providers' "$state/log" || fail "18: failed provider not reloaded"
[ -f "$marker" ] || fail "18: no marker"
echo "$stale_failed" > "$state/oidc_status.json"
echo fail > "$state/oidc_reload"
if run; then fail "18b: exit 0 with discovery still down"; fi
[ -f "$marker" ] && fail "18b: marker with discovery still down"
grep -q 'OIDC provider authentik failed to load' "$work/out" || fail "18b: no failure line: $(cat "$work/out")"
echo ok > "$state/oidc_reload"
ok "18c"

echo null > "$state/oidc_status.json"
printf '3\t{"state":"ok"}\n' > "$state/oidc_queue"
ok "19 status absent while loading"
grep -qx 'PUT /api/v1/auth/oidc/providers' "$state/log" && fail "19: providers PUT while status was only absent"
[ "$(grep -cx 'GET /api/v1/auth/oidc/providers' "$state/log")" -ge 4 ] || fail "19: verify did not poll"
[ -f "$marker" ] || fail "19: no marker"

printf '%s' "$oidc5" > "$OIDC_SECRET_FILE"
touch "$state/restart_fails"
if run; then fail "20: exit 0 when the restart request fails"; fi
[ -f "$marker" ] && fail "20: marker when the restart request fails"
[ -f "$pending" ] || fail "20: pending dropped after a failed restart request"
grep -q 'restart request for bindery.service failed' "$work/out" || fail "20: no failure line: $(cat "$work/out")"
rm "$state/restart_fails"
touch "$state/restart_noop"
ok "20b unchanged invocation"
[ -f "$marker" ] && fail "20b: marker before bindery restarted"
restarted || fail "20b: restart not requested again"
[ -f "$pending" ] || fail "20b: pending dropped without a restart"
printf '%s' "$oidc6" > "$OIDC_SECRET_FILE"
if run; then fail "20c: exit 0 on a second restart-requiring change in a row"; fi
[ -f "$marker" ] && fail "20c: marker when the loop guard trips"
grep -q 'bindery.restarts' "$work/out" || fail "20c: loop guard message does not name the file: $(cat "$work/out")"
rm "$state/restart_noop"
"$SYSTEMCTL" restart --no-block bindery.service
ok "20d after a confirmed restart"
grep -qx 'PUT /api/v1/auth/oidc/providers' "$state/log" || fail "20d: rotated secret not written"
[ -f "$marker" ] && fail "20d: marker before bindery restarted"
ok "20e"
[ -f "$marker" ] || fail "20e: no marker"
[ -f "$pending" ] && fail "20e: pending left"
[ -f "$READY_DIR/bindery.restarts" ] && fail "20e: restart counter left"

inflight="$READY_DIR/bindery.oidc-inflight"
cp "$state/invocation" "$inflight"
ok "21 unconfirmed reload left behind"
[ -f "$marker" ] && fail "21: marker while an earlier reload is unconfirmed"
grep -q 'earlier reload is unconfirmed' "$work/out" || fail "21: no unconfirmed line: $(cat "$work/out")"
restarted || fail "21: no restart requested"
ok "21b"
[ -f "$inflight" ] && fail "21b: inflight left after a restart"
[ -f "$marker" ] || fail "21b: no marker after the restart"

echo '[]' > "$state/providers.json"
echo null > "$state/oidc_status.json"
jq -n --arg i "$OIDC_ISSUER" --rawfile s "$OIDC_SECRET_FILE" '[{id: "authentik", name: "Authentik", issuer: $i,
    client_id: "bindery-client", scopes: ["openid", "profile", "email"],
    allowed_groups: ["book-users", "arr-admins"], client_secret: $s}]' > "$work/run-a.json"
echo 4 > "$state/oidc_delay_next"
"$real_curl" -sS -o /dev/null -X PUT -H "X-Api-Key: $api_key" -H 'Content-Type: application/json' \
    --data-binary "@$work/run-a.json" "$BINDERY_URL/api/v1/auth/oidc/providers"
cp "$state/invocation" "$inflight"
echo 6 > "$state/oidc_delay_next"
echo fail > "$state/oidc_reload"
printf '%s' "$oidc7" > "$OIDC_SECRET_FILE"
ok "22 run B after interrupted run A"
echo 0 > "$state/oidc_delay_next"
[ -f "$marker" ] && fail "22: marker accepted from run A's late reload"
restarted || fail "22: no restart requested"
grep -qx 'PUT /api/v1/auth/oidc/providers' "$state/log" || fail "22: rotated secret not written"
if run; then fail "22b: exit 0 while the restarted provider fails"; fi
[ -f "$marker" ] && fail "22b: marker while the restarted provider fails"
echo ok > "$state/oidc_reload"
ok "22c"
[ -f "$marker" ] || fail "22c: no marker"
[ -f "$inflight" ] && fail "22c: inflight left after a confirmed load"

printf '%s' "$prowlarr_key2" > "$PROWLARR_KEY_FILE"
ok "14 rotated prowlarr key"
expect_writes "14" "POST /api/v1/prowlarr/1/sync;PUT /api/v1/prowlarr/1;"
[ "$(st prowlarr '.[0].apiKey')" = "$prowlarr_key2" ] || fail "14: prowlarr key not rotated"

printf '%s' "$ntfy_pw2" > "$NTFY_PASSWORD_FILE"
ok "15 rotated ntfy password"
expect_writes "15" "POST /api/v1/prowlarr/1/sync;PUT /api/v1/notification/1;"
[ "$(st notification '.[0].headers | fromjson | .Authorization')" = "Basic $ntfy_b64_2" ] || fail "15: ntfy header not rotated"

jq '(.[] | select(.name == "decypharr-qbit") | .password) = ""' "$state/downloadclient.json" > "$state/dc.tmp"
mv "$state/dc.tmp" "$state/downloadclient.json"
ok "16 credential not configured"
expect_writes "16" "POST /api/v1/downloadclient/1/test;POST /api/v1/prowlarr/1/sync;PUT /api/v1/downloadclient/1;"
[ "$(st downloadclient '.[] | select(.name == "decypharr-qbit") | .password')" = "$token1" ] || fail "16: password not resent"

for bad in "$inject_lf" "$inject_cr"; do
    printf '%s' "$bad" > "$API_KEY_FILE"
    if run; then fail "17: exit 0 with a control character in the API key"; fi
    [ -f "$marker" ] && fail "17: marker with a control character in the API key"
    grep -q 'bindery_api_key has non-printable characters' "$work/out" || fail "17: no rejection line"
    [ -s "$state/log" ] && fail "17: request sent with a bad API key"
done
printf '%s' "$api_key" > "$API_KEY_FILE"
ok "17b"

drifted=(author.monitor_on_book_add=false search.interval=6h import.ebook.content_check=warn import.audiobook.content_check=off
    requests.removal_self_service=true requests.removal_self_service_delete_files=true)
for kv in "${drifted[@]}"; do
    k=${kv%%=*}
    want=""
    for d in "${declared[@]}"; do
        if [ "${d%%=*}" = "$k" ]; then want=${d#*=}; fi
    done
    printf '%s' "${kv#*=}" > "$state/settings/$k"
    ok "23 drift $k"
    expect_writes "23 $k" "POST /api/v1/prowlarr/1/sync;PUT /api/v1/setting/$k;"
    [ "$(cat "$state/settings/$k")" = "$want" ] || fail "23: $k not read back as $want"
    [ -f "$marker" ] || fail "23: no marker after $k drift"
    if [ "$k" = search.interval ]; then
        grep -q 'setting search.interval changed; restart bindery.service' "$work/out" || fail "23: no restart-required line: $(cat "$work/out")"
    else
        grep -q 'restart bindery.service for the new interval' "$work/out" && fail "23: restart-required line for $k"
    fi
    restarted && fail "23: bindery.service restarted for $k"

    rm -f "$state/settings/$k"
    ok "24 unset $k"
    expect_writes "24 $k" "POST /api/v1/prowlarr/1/sync;PUT /api/v1/setting/$k;"
    [ "$(cat "$state/settings/$k")" = "$want" ] || fail "24: $k not written after a 404"

    printf '%s' "${kv#*=}" > "$state/settings/$k"
    echo "PUT /api/v1/setting/$k" > "$state/ignore"
    if run; then fail "25: exit 0 when $k reads back wrong"; fi
    [ -f "$marker" ] && fail "25: marker when $k reads back wrong"
    grep -q "setting $k still differs" "$work/out" || fail "25: no drift line for $k: $(cat "$work/out")"
    : > "$state/ignore"
    ok "25b $k"
    [ "$(cat "$state/settings/$k")" = "$want" ] || fail "25b: $k not restored"
done

secrets=("$api_key" "$oidc1" "$oidc2" "$oidc3" "$oidc4" "$oidc5" "$oidc6" "$oidc7" "$prowlarr_key" "$prowlarr_key2" "$token1" "$token2"
    "$ntfy_pw" "$ntfy_pw2" "$ntfy_b64" "$ntfy_b64_2" KEYLF-abc KEYCR-abc X-Injected BODY-LEAK-MARKER)
for v in "${secrets[@]}"; do
    if grep -qaF -- "$v" "$work/argv"; then fail "9: a secret reached argv"; fi
done
grep -qaF -- "-K" "$work/argv" || fail "9: curl not given a config file"
for v in "${secrets[@]}"; do
    if grep -qaF -- "$v" "$work/allout"; then fail "9: a secret reached stdout/stderr"; fi
done

echo "bindery-bootstrap: all cases pass"
