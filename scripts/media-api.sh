#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat >&2 << 'EOF'
usage: media-api <sonarr|radarr|prowlarr|seerr|jellyfin> <METHOD> <path> [body|@file|-] [--write]
  path is relative to the app's API root, with spaces percent-encoded.
  Any METHOD other than GET needs --write. Secrets in responses are printed as REDACTED.
  A body must be JSON. Pass a sensitive body as - (stdin) or @file: an inline body
  is visible in the process arguments.
EOF
    exit 2
}

die() {
    echo "media-api: $1" >&2
    exit 1
}

require_readable() {
    [ -r "$1" ] || die "cannot read $1 (run with sudo)"
}

write=0
args=()
for arg in "$@"; do
    if [ "$arg" = --write ]; then
        write=1
    else
        args+=("$arg")
    fi
done
if [ "${#args[@]}" -lt 3 ] || [ "${#args[@]}" -gt 4 ]; then usage; fi

app=${args[0]}
method=${args[1]^^}
path=${args[2]#/}

case "$app" in
    sonarr) base=$MEDIA_API_SONARR_URL key_file=$MEDIA_API_SONARR_KEY_FILE ;;
    radarr) base=$MEDIA_API_RADARR_URL key_file=$MEDIA_API_RADARR_KEY_FILE ;;
    prowlarr) base=$MEDIA_API_PROWLARR_URL key_file=$MEDIA_API_PROWLARR_KEY_FILE ;;
    seerr) base=$MEDIA_API_SEERR_URL key_file=$MEDIA_API_SEERR_SETTINGS ;;
    jellyfin) base=$MEDIA_API_JELLYFIN_URL key_file=$MEDIA_API_JELLYFIN_PASSWORD_FILE ;;
    *) usage ;;
esac
case "$method" in
    GET) ;;
    POST | PUT | PATCH | DELETE) [ "$write" = 1 ] || die "$method changes state; add --write" ;;
    *) usage ;;
esac

unsafe='[[:space:][:cntrl:]"\\]'
[[ ! $path =~ $unsafe ]] || die "percent-encode spaces, quotes and backslashes in the path"
lower=${path,,}
[[ ! $lower =~ ^/*https?: ]] || die "pass a path relative to the API root, not a URL"
route=${lower%%[?#]*}
[[ ! $route =~ %(2e|2f|5c|25|7f|[01][0-9a-f]) ]] || die "encoded dots, slashes and control characters are not allowed in the path"
[[ ! /$route/ =~ /\.\./ ]] || die "'..' is not allowed in the path"

body=
if [ "${#args[@]}" -eq 4 ]; then
    case "${args[3]}" in
        -) body=$(cat) ;;
        @*) body=$(< "${args[3]#@}") ;;
        *) body=${args[3]} ;;
    esac
fi
redacted_body="the body contains REDACTED, which would overwrite a real secret"
[[ $body != *REDACTED* ]] || die "$redacted_body"
if [ -n "$body" ]; then
    found=$(printf '%s' "$body" | jq -s '
        def texts: .. | (objects | keys[]), (strings | ., (try (fromjson | texts) catch empty));
        any(texts; contains("REDACTED"))' 2> /dev/null) || die "the body is not valid JSON"
    [ "$found" = false ] || die "$redacted_body"
fi

require_readable "$key_file"

secrets=()
for file in "$MEDIA_API_SONARR_KEY_FILE" "$MEDIA_API_RADARR_KEY_FILE" "$MEDIA_API_PROWLARR_KEY_FILE" \
    "$MEDIA_API_JELLYFIN_PASSWORD_FILE"; do
    if [ -r "$file" ]; then secrets+=("$(< "$file")"); fi
done
if [ -r "$MEDIA_API_SEERR_SETTINGS" ]; then
    secrets+=("$(jq -r '.main.apiKey // empty' "$MEDIA_API_SEERR_SETTINGS")")
fi

work=$(mktemp -d)
auth=
token=

request() {
    local verb=$1 url=$2 data=$3 header
    local opts=(-q -sS --globoff --path-as-is --noproxy '*' --connect-timeout 5 --max-time 300
        -X "$verb" -o "$work/response" -w '%{http_code} %{content_type}')
    [[ ! $auth$url =~ [[:cntrl:]] ]] || die "refusing a control character in the URL or auth header"
    header=$(printf '%s' "$auth" | jq -Rs .)
    if [ -n "$data" ]; then
        opts+=(-H 'Content-Type: application/json' --data-binary @-)
    fi
    : > "$work/response"
    printf '%s' "$data" | curl "${opts[@]}" -K <(printf 'header = %s\n' "$header") "$url"
}

cleanup() {
    local code=$?
    if [ -n "$token" ]; then
        local logout_meta=""
        if ! logout_meta=$(request POST "${base}Sessions/Logout" "") || [[ $logout_meta != 2* ]]; then
            echo "media-api: jellyfin logout failed" >&2
            [ "$code" != 0 ] || code=1
        fi
    fi
    rm -rf "$work"
    exit "$code"
}
trap cleanup EXIT

case "$app" in
    sonarr | radarr | prowlarr)
        auth="X-Api-Key: $(< "$key_file")"
        ;;
    seerr)
        key=$(jq -er '.main.apiKey' "$key_file") || die "no API key in $key_file"
        auth="X-Api-Key: $key"
        ;;
    jellyfin)
        client="MediaBrowser Client=\"media-api\", Device=\"cli\", DeviceId=\"media-api-$$\", Version=\"1\""
        auth="Authorization: $client"
        login=$(jq -n --rawfile p "$key_file" '{Username: "admin", Pw: ($p | rtrimstr("\n"))}')
        status=$(request POST "${base}Users/AuthenticateByName" "$login")
        status=${status%% *}
        [ "$status" = 200 ] || die "jellyfin login failed: HTTP $status"
        token=$(jq -er '.AccessToken' "$work/response") || die "jellyfin login returned no token"
        auth="Authorization: $client, Token=\"$token\""
        secrets+=("$token")
        ;;
esac

redaction=$(
    cat << 'EOF'
($secrets | split("\n") | map(select(length > 0) | ., @uri) | unique) as $known
| def mentions(words): ascii_downcase as $low | any(words; . as $word | $low | contains($word));
def scrub:
  reduce $known[] as $s (.; if contains($s) then split($s) | join("REDACTED") else . end)
  | if contains("@") then
      gsub("(?<k>[a-z][a-z0-9+.-]*:(\\\\?/){2})[^/?#\"'<>[:space:]\\\\]*@"; .k + "REDACTED@"; "i")
    else . end
  | if contains("=") or contains("%3") then
      gsub("(?<k>([?&;]|%3f|%26)([a-z0-9_.-]*(api_?key|token|password|passwd|passkey|secret|rss_?key|auth_?key|torrent_?pass|cookie)|key|auth|sig|signature|pass|pwd)(=|%3d))((?!%26)[^&\"'<>[:space:]\\\\])+"; .k + "REDACTED"; "i")
    else . end
  | if mentions("authorization", "x-api-key", "x-emby-token", "x-mediabrowser-token", "cookie") then
      gsub("(?<k>(authorization|x-api-key|x-emby-token|x-mediabrowser-token|cookie)[\"']?[[:space:]]*[:=][[:space:]]*[\"']?)[^\"'\r\n][^\r\n]*"; .k + "REDACTED"; "i")
    else . end
  | if mentions("bearer", "basic") then
      gsub("(?<k>(bearer|basic)[[:space:]]+)(?=[a-z._~-]*[0-9+/=])[a-z0-9._~+/=-]{8,}"; .k + "REDACTED"; "i")
    else . end
  | if contains("=\"") then gsub("(?<k>token=\")[^\"]+"; .k + "REDACTED"; "i") else . end
  | if contains("\"") then
      gsub("(?<k>\"[a-z0-9_-]*(api[_-]?key|password|passwd|token|secret|passkey)\"[[:space:]]*:[[:space:]]*\")(\\\\.|[^\"\\\\])+"; .k + "REDACTED"; "i")
    else . end;
def scrub_text:
  scrub
  | gsub("-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?(-----END [A-Z0-9 ]*PRIVATE KEY-----|\\z)"; "REDACTED"; "m")
  | gsub("(?<k><[^<>/]*(api_?key|password|passkey|token|secret)[^<>/]*>)[^<]+"; .k + "REDACTED"; "i")
  | gsub("(?<k>(api[_ -]?key|passkey|passwd|password|secret|token|credential|rss[_ -]?key|private[_ -]?key)[a-z0-9_-]*[\"'\\\\]*[[:space:]]*(=|:|%3d))(?![[:space:]\"'\\\\]*REDACTED)[^\r\n]+"; .k + "REDACTED"; "i");
def secretname:
  type == "string"
  and mentions("key", "pass", "pw", "secret", "token", "cookie", "credential", "auth", "connection", "webhook", "vapid", "bot")
  and test("((api|access|secret|private|encryption|rss)[_-]?key|passkey|password|password_?confirmation|passwd|(auth|smtp|torrent)_?pass|^pass|^(new|current)?pw|pwd|secret|token|cookie|credential|authorization|auth_?header|connection_?string|webhook_?url|vapid_?private|bot_?api)s?$"; "i");
def hide:
  if . == null or type == "boolean" or (type == "string" and test("^[*]*$")) then . else "REDACTED" end;
def redact(clean):
  walk(
    if type == "string" then
      (if .[0:1] | . == "{" or . == "[" or . == " " or . == "\n" or . == "\t" or . == "\r" then
          (try fromjson catch null) | if type == "object" or type == "array" then . else null end
        else null end) as $inner
      | if $inner == null then clean else $inner | redact(clean) | tojson end
    elif type == "object" then
      (if has("value")
          and (([.name, .key] | any(secretname)) or (.privacy == "password") or (.privacy == "apiKey"))
        then .value |= hide else . end)
      | with_entries((if .key | secretname then .value |= hide else . end) | .key |= scrub)
    else . end);
EOF
)

meta=$(request "$method" "$base$path" "$body")
status=${meta%% *}
content_type=${meta#"$status"}
content_type=${content_type# }

if [ -s "$work/response" ]; then
    if jq empty "$work/response" 2> /dev/null; then
        clean=scrub
        [[ $status == 2* ]] || clean=scrub_text
        jq --rawfile secrets <(printf '%s\n' "${secrets[@]}") "$redaction redact($clean)" "$work/response"
    else
        textual='^($|text/|application/([a-z0-9.-]+\+)?(json|xml))'
        if [[ ${content_type,,} =~ $textual ]] && [ "$(tr -d '\000' < "$work/response" | wc -c)" = "$(wc -c < "$work/response")" ]; then
            jq -Rsj --rawfile secrets <(printf '%s\n' "${secrets[@]}") "$redaction scrub_text" "$work/response"
        else
            die "HTTP $status: not printing a non-text response (${content_type:-no content type})"
        fi
    fi
fi
[[ $status == 2* ]] || die "HTTP $status"
