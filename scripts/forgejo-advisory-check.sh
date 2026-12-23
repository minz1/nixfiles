#!/usr/bin/env bash
set -euo pipefail

prom="$TEXTFILE_DIR/forgejo-advisory.prom"
tmp="$(mktemp "$TEXTFILE_DIR/.forgejo-advisory.XXXXXX")"
trap 'rm -f "$tmp"' EXIT

fetch() {
    curl -fsS --proto '=https' --connect-timeout 10 --max-time 30 --retry 2 --retry-delay 5 "$1"
}

deployed_version() {
    local version="${FORGEJO_DEPLOYED_VERSION:-}"
    if [ -z "$version" ]; then
        version="$(fetch "$FORGEJO_VERSION_URL" | jq -er '.version')" || return 1
    fi
    jq -ern --arg version "$version" \
        '$version | capture("^v?(?<v>[0-9]+\\.[0-9]+\\.[0-9]+)([+-].*)?$").v'
}

latest_release() {
    fetch "$FORGEJO_API_URL/forgejo/releases?draft=false&pre-release=false&limit=50" \
        | jq -er --arg deployed "$1" '
            ($deployed | split(".")[0]) as $major
            | [.[]
                | select(.draft != true and .prerelease != true)
                | .tag_name
                | capture("^v(?<v>[0-9]+\\.[0-9]+\\.[0-9]+)$").v
                | select(split(".")[0] == $major)]
            | max_by(split(".") | map(tonumber)) // empty'
}

latest_advisory() {
    local dates
    dates="$(fetch "$FORGEJO_API_URL/security-announcements/issues?state=all&type=issues&limit=50" \
        | jq -er '.[] | .created_at | strings')" || return 1
    date -f - +%s <<< "$dates" | sort -n | tail -n 1
}

is_newer() {
    jq -n --arg latest "$1" --arg deployed "$2" '
        def parts: split(".") | map(tonumber);
        if ($latest | parts) > ($deployed | parts) then 1 else 0 end'
}

if deployed="$(deployed_version)" && latest="$(latest_release "$deployed")" && advisory="$(latest_advisory)"; then
    update="$(is_newer "$latest" "$deployed")"
    cat > "$tmp" << METRICS
# TYPE forgejo_advisory_check_success gauge
forgejo_advisory_check_success 1
# TYPE forgejo_advisory_check_last_success_timestamp_seconds gauge
forgejo_advisory_check_last_success_timestamp_seconds $(date +%s)
# TYPE forgejo_update_available gauge
forgejo_update_available{deployed="$deployed",latest="$latest"} $update
# TYPE forgejo_security_advisory_latest_timestamp gauge
forgejo_security_advisory_latest_timestamp $advisory
METRICS
else
    echo "forgejo-advisory-check: could not read the deployed version or the Forgejo feeds" >&2
    if [ -f "$prom" ]; then
        sed 's/^forgejo_advisory_check_success .*/forgejo_advisory_check_success 0/' "$prom" > "$tmp"
    else
        printf '# TYPE forgejo_advisory_check_success gauge\nforgejo_advisory_check_success 0\n' > "$tmp"
    fi
fi

chmod 0644 "$tmp"
mv "$tmp" "$prom"
