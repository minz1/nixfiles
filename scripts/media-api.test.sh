#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/media-api.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
export STUB_WORK="$work" PATH="$work/bin:$PATH"

cat > "$work/bin/curl" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_WORK/argv.log"
out='' previous='' config='' data=0
for arg in "$@"; do
    case "$previous" in
        -o) out=$arg ;;
        -K) config=$(cat "$arg") ;;
        --data-binary) data=1 ;;
    esac
    previous=$arg
done
printf '%s\n' "$config" >> "$STUB_WORK/config.log"
if [ "$data" = 1 ]; then
    cat >> "$STUB_WORK/body.log"
    echo >> "$STUB_WORK/body.log"
fi
case "${!#}" in
    */Users/AuthenticateByName)
        printf '{"AccessToken":"%s"}' "${STUB_TOKEN:-jellytoken123}" > "$out"
        printf '200 application/json'
        ;;
    */Sessions/Logout) : > "$out"; printf '%s ' "${STUB_LOGOUT:-204}"; exit "${STUB_LOGOUT_RC:-0}" ;;
    *)
        cat "$STUB_WORK/response" > "$out"
        printf '%s %s' "${STUB_STATUS:-200}" "${STUB_TYPE-application/json; charset=utf-8}"
        ;;
esac
EOF
sed -i "1s|.*|#!$BASH|" "$work"/bin/*
chmod +x "$work"/bin/*

printf 'sonarrkey111\n' > "$work/sonarr.key"
printf 'radarrkey222\n' > "$work/radarr.key"
printf 'prowlarrkey333\n' > "$work/prowlarr.key"
printf 'adminpass444\n' > "$work/jellyfin.pass"
echo '{"main":{"apiKey":"seerr+key/555="}}' > "$work/seerr.json"
export MEDIA_API_SONARR_URL=http://sonarr/api/v3/ MEDIA_API_RADARR_URL=http://radarr/api/v3/
export MEDIA_API_PROWLARR_URL=http://prowlarr/api/v1/ MEDIA_API_SEERR_URL=http://seerr/api/v1/
export MEDIA_API_JELLYFIN_URL=http://jellyfin/
export MEDIA_API_SONARR_KEY_FILE="$work/sonarr.key" MEDIA_API_RADARR_KEY_FILE="$work/radarr.key"
export MEDIA_API_PROWLARR_KEY_FILE="$work/prowlarr.key" MEDIA_API_SEERR_SETTINGS="$work/seerr.json"
export MEDIA_API_JELLYFIN_PASSWORD_FILE="$work/jellyfin.pass"

fail() {
    echo "FAIL: $1: $(cat "$work/out" "$work/err")" >&2
    exit 1
}
reset() {
    : > "$work/argv.log"
    : > "$work/config.log"
    : > "$work/body.log"
    echo '{}' > "$work/response"
}
run() {
    bash "$script" "$@" > "$work/out" 2> "$work/err"
}
no_secret_in() {
    if grep -qF -e sonarrkey111 -e radarrkey222 -e prowlarrkey333 -e adminpass444 -e jellytoken123 -e 'seerr+key/555=' -- "$1"; then
        fail "$2"
    fi
}

reset
if run sonarr GET; then fail "1: missing path accepted"; fi
if run lidarr GET system/status; then fail "1: unknown app accepted"; fi
if run sonarr TRACE system/status; then fail "1: unknown method accepted"; fi
if run sonarr GET 'series lookup'; then fail "1: unencoded space accepted"; fi
for method in POST put PATCH DELETE; do
    if run sonarr "$method" command; then fail "1: $method accepted without --write"; fi
done
if run sonarr PUT config/host '{"apiKey":"REDACTED"}' --write; then fail "1: redacted body accepted"; fi
[ ! -s "$work/argv.log" ] || fail "1: a refused call reached curl"

reset
run sonarr GET /series || fail "2: GET failed"
grep -q ' http://sonarr/api/v3/series$' "$work/argv.log" || fail "2: URL"
grep -qxF 'header = "X-Api-Key: sonarrkey111"' "$work/config.log" || fail "2: key not sent through the config"
no_secret_in "$work/argv.log" "2: key on curl argv"
run radarr GET movie || fail "2: radarr GET failed"
run prowlarr GET indexer || fail "2: prowlarr GET failed"
run seerr GET status || fail "2: seerr GET failed"
grep -qxF 'header = "X-Api-Key: seerr+key/555="' "$work/config.log" || fail "2: seerr key not read from settings"
no_secret_in "$work/argv.log" "2: key on curl argv"

reset
cat > "$work/response" << 'EOF'
{
  "apiKey": "unknownsecret1",
  "options": {"webhookUrl": "https://hooks.example/unknownsecret2", "authHeader": "unknownsecret3"},
  "fields": [
    {"name": "password", "value": "unknownsecret4"},
    {"name": "apiKey", "value": "********"},
    {"key": "Authorization", "value": "unknownsecret5"},
    {"name": "username", "value": "visibleuser"}
  ],
  "downloadUrl": "https://x/dl?apikey=unknownsecret6&link=abc&token=unknownsecret7",
  "embedded": "[{\"ApiKey\":\"unknownsecret8\"}]",
  "note": "leaked sonarrkey111 radarrkey222 prowlarrkey333 seerr+key/555=",
  "HasPassword": true
}
EOF
run sonarr GET release || fail "3: GET failed"
no_secret_in "$work/out" "3: known secret printed"
if grep -q unknownsecret "$work/out"; then fail "3: secret field printed"; fi
jq -e '.fields[1].value == "********" and .fields[3].value == "visibleuser" and .HasPassword == true' "$work/out" > /dev/null \
    || fail "3: masked or harmless value changed"
jq -e '.downloadUrl == "https://x/dl?apikey=REDACTED&link=abc&token=REDACTED"' "$work/out" > /dev/null || fail "3: URL parameters"

reset
printf 'GET /x?apikey=unknownsecret9 key=sonarrkey111\n"password": "unknownsecret10"\n' > "$work/response"
run prowlarr GET log/file/prowlarr.txt || fail "4: text GET failed"
no_secret_in "$work/out" "4: known secret in text"
if grep -q unknownsecret "$work/out"; then fail "4: secret in text printed"; fi

reset
echo '{"message":"bad key radarrkey222"}' > "$work/response"
if STUB_STATUS=401 run radarr GET system/status; then fail "5: HTTP 401 exits zero"; fi
grep -q 'HTTP 401' "$work/err" || fail "5: status not reported"
grep -q 'bad key REDACTED' "$work/out" || fail "5: error body not shown redacted"

reset
echo '{"name":"x","apiKey":"bodysecret"}' > "$work/input"
run sonarr POST command "@$work/input" --write || fail "6: POST from file failed"
grep -q bodysecret "$work/body.log" || fail "6: file body not sent"
run sonarr POST command - --write < "$work/input" || fail "6: POST from stdin failed"
[ "$(grep -c bodysecret "$work/body.log")" = 2 ] || fail "6: stdin body not sent"
if grep -q bodysecret "$work/argv.log"; then fail "6: body on curl argv"; fi

reset
echo '{"Items":[{"AccessToken":"unknownsecret11"}],"echo":"jellytoken123"}' > "$work/response"
run jellyfin GET Auth/Keys || fail "7: jellyfin GET failed"
no_secret_in "$work/out" "7: token printed"
if grep -q unknownsecret "$work/out"; then fail "7: listed token printed"; fi
no_secret_in "$work/argv.log" "7: password or token on curl argv"
grep -q '"Pw": *"adminpass444"' "$work/body.log" || fail "7: password not sent in the body"
grep -q 'Token=\\"jellytoken123\\"' "$work/config.log" || fail "7: token not sent"
[ "$(grep -c ' http://jellyfin/Sessions/Logout$' "$work/argv.log")" = 1 ] || fail "7: session not closed"
if STUB_STATUS=500 run jellyfin GET System/Info; then fail "7: HTTP 500 exits zero"; fi
[ "$(grep -c ' http://jellyfin/Sessions/Logout$' "$work/argv.log")" = 2 ] || fail "7: session not closed after a failure"

cat > "$work/bin/fleet" << 'EOF'
#!/usr/bin/env bash
echo admin@media
EOF
cat > "$work/bin/ssh" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STUB_WORK/ssh.argv"
cat > "$STUB_WORK/ssh.stdin"
EOF
sed -i "1s|.*|#!$BASH|" "$work"/bin/fleet "$work"/bin/ssh
chmod +x "$work"/bin/fleet "$work"/bin/ssh
remote="$(dirname "$script")/media-api-remote.sh"
bash "$remote" sonarr POST command '{"apiKey":"bodysecret"}' --write || fail "8: remote call failed"
grep -qxF 'sudo -n media-api sonarr POST command - --write' "$work/ssh.argv" || fail "8: body not moved off the command line"
grep -qF bodysecret "$work/ssh.stdin" || fail "8: body not piped"
bash "$remote" sonarr GET 'release?episodeId=1&x=2' < /dev/null || fail "8: remote GET failed"
grep -qxF 'sudo -n media-api sonarr GET release\?episodeId=1\&x=2' "$work/ssh.argv" || fail "8: path not quoted for the remote shell"

reset
for path in '../config' 'series/../../initialize.json' 'series/..' '%2e%2e/initialize.json' 'series/%2E./x' '.%2e/x' \
    'series%2f..%2fx' '%252e%252e/x' 'series\..\x' $'series\nx' $'series\tx' 'http://evil/x' 'HTTPS://evil/x' '/https://evil/x'; do
    if run sonarr GET "$path"; then fail "9: accepted path $path"; fi
done
[ ! -s "$work/argv.log" ] || fail "9: a refused path reached curl"
run sonarr GET 'series/lookup?term=a%2e%2e/..%20b' || fail "9: dots in the query refused"
run prowlarr GET log/file/prowlarr..txt || fail "9: dots inside a segment refused"
grep -q -- ' --path-as-is ' "$work/argv.log" || fail "9: curl may normalise the path"

reset
cat > "$work/response" << 'EOF'
{
  "url": "https://bob:unknownsecret20@host.example/x?apikey=unknownsecret21",
  "proxy": "socks5://unknownsecret22@10.0.0.1:1080",
  "secret": {"inner": "unknownsecret23"},
  "apiKeys": ["unknownsecret24"],
  "password": 9999912345,
  "authPass": "unknownsecret25",
  "fields": [
    {"name": "cookie", "value": {"a": "unknownsecret26"}},
    {"name": "x", "key": "Authorization", "value": ["unknownsecret27"]},
    {"name": "odd", "privacy": "apiKey", "value": "unknownsecret28"}
  ],
  "embedded": "{\"token\":{\"a\":\"unknownsecret29\"}}",
  "padded": " \n[{\"apiKeys\":[\"unknownsecret32\"]}]",
  "cr_padded": "\r{\"apiKeys\":[\"unknownsecret33\"]}",
  "number": " 5",
  "header": "Authorization: Bearer unknownsecret30",
  "encoded": "seerr%2Bkey%2F555%3D",
  "nested": "/dl?link=https%3A%2F%2Fx%3Fapikey%3Dunknownsecret31%26a%3D1",
  "requirePassword": false,
  "sortKey": "title",
  "note": "Basic authentication is enabled",
  "home": "https://host.example/a@b"
}
EOF
run seerr GET settings/main || fail "10: GET failed"
if grep -q -e unknownsecret -e 9999912345 -e 'seerr%2Bkey' "$work/out"; then fail "10: secret printed"; fi
jq -e '.requirePassword == false and .sortKey == "title" and .note == "Basic authentication is enabled"
    and .home == "https://host.example/a@b" and .url == "https://REDACTED@host.example/x?apikey=REDACTED"
    and .secret == "REDACTED" and .number == " 5"' "$work/out" > /dev/null || fail "10: harmless value changed or wrong shape"

reset
cat > "$work/response" << 'EOF'
2026-12-23 Calling https://bob:unknownsecret40@host.example/api
Authorization: MediaBrowser Client="x", Token="unknownsecret41"
Set-Cookie: sid=unknownsecret42; Path=/
password = unknownsecret43 and more unknownsecret44
<ApiKey>unknownsecret45</ApiKey>
ClientSecret: 'unknownsecret46'
X-Api-Key: unknownsecret47
-----BEGIN RSA PRIVATE KEY-----
unknownsecret48
-----END RSA PRIVATE KEY-----
token refresh finished
EOF
STUB_TYPE='text/plain; charset=utf-8' run sonarr GET log/file/sonarr.txt || fail "11: text GET failed"
if grep -q unknownsecret "$work/out"; then fail "11: secret in text printed"; fi
grep -qx 'token refresh finished' "$work/out" || fail "11: harmless line changed"

reset
echo '{"message":"login failed for password: unknownsecret50"}' > "$work/response"
if STUB_STATUS=500 run radarr GET system/status; then fail "12: HTTP 500 exits zero"; fi
if grep -q unknownsecret "$work/out"; then fail "12: secret in error body printed"; fi
printf 'opaque unknownsecret51' > "$work/response"
for type in application/octet-stream application/zip; do
    if STUB_TYPE=$type run sonarr GET backup; then fail "12: $type exits zero"; fi
    if grep -q unknownsecret "$work/out" "$work/err"; then fail "12: $type body printed"; fi
done
printf 'bin\000unknownsecret52' > "$work/response"
if STUB_TYPE=text/plain run sonarr GET backup; then fail "12: NUL body exits zero"; fi
if grep -q unknownsecret "$work/out"; then fail "12: NUL body printed"; fi

reset
for body in '{"apiKey":"\u0052EDACTED"}' '{"\u0052EDACTED":1}' '[{"a":["x\u0052EDACTED"]}]' \
    '{"a":"{\"apiKey\":\"\\u0052EDACTED\"}"}' '{"apiKey":"\u0052EDACTED",}' 'not json'; do
    if run sonarr PUT config/host "$body" --write; then fail "13: accepted body $body"; fi
done
[ ! -s "$work/argv.log" ] || fail "13: a refused body reached curl"

reset
printf 'sonarrkey111\nurl = "http://evil/"\n' > "$work/bad.key"
if MEDIA_API_SONARR_KEY_FILE="$work/bad.key" run sonarr GET series; then fail "14: newline in key accepted"; fi
[ ! -s "$work/argv.log" ] || fail "14: newline key reached curl"
if STUB_TOKEN='x\nurl = http://evil/' run jellyfin GET System/Info; then fail "14: newline in token accepted"; fi
if grep -q evil "$work/config.log"; then fail "14: injected line reached the curl config"; fi
printf 'quo"te\\back\n' > "$work/odd.key"
MEDIA_API_SONARR_KEY_FILE="$work/odd.key" run sonarr GET series || fail "14: quoted key failed"
grep -qxF 'header = "X-Api-Key: quo\"te\\back"' "$work/config.log" || fail "14: key not escaped"
reset
if STUB_LOGOUT=500 run jellyfin GET System/Info; then fail "14: failed logout exits zero"; fi
if STUB_LOGOUT=200 STUB_LOGOUT_RC=56 run jellyfin GET System/Info; then fail "14: logout curl error with HTTP 200 exits zero"; fi

rm "$work/ssh.argv"
if bash "$remote" sonarr POST command '{"a":' '"unknownsecret60"}' --write 2> "$work/err"; then fail "15: split body accepted"; fi
if bash "$remote" sonarr GET $'series\nid' 2> "$work/err"; then fail "15: newline argument accepted"; fi
[ ! -e "$work/ssh.argv" ] || fail "15: a refused call reached ssh"
bash "$remote" sonarr POST command $'{\n"a": 1\n}' --write || fail "15: multi-line body refused"
grep -qxF 'sudo -n media-api sonarr POST command - --write' "$work/ssh.argv" || fail "15: multi-line body on the command line"

echo "media-api tests passed"
