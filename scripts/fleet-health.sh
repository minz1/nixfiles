#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "usage: fleet-health [--textfile <path>]" >&2
    exit 2
}

textfile=""
case "$#" in
    0) ;;
    2)
        [ "$1" = --textfile ] || usage
        textfile="$2"
        ;;
    *) usage ;;
esac

detail=""

probe_url() {
    local url="$1" statuses="$2" ca="$3" limit="$4" code rc=0
    local args=(-sS -o /dev/null -w '%{http_code}' --noproxy '*' --max-time "$limit")
    [ -z "$ca" ] || args+=(--cacert "$ca")
    code=$(curl "${args[@]}" "$url" 2> /dev/null) || rc=$?
    if [ "$rc" -ne 0 ]; then
        detail="$url: curl exit $rc"
        return 1
    fi
    detail="$url: HTTP $code"
    [[ ",$statuses," == *",$code,"* ]]
}

probe_tcp() {
    local port="$1" limit="$2"
    detail="127.0.0.1:$port"
    timeout "$limit" bash -c "exec 3<> /dev/tcp/127.0.0.1/$port" 2> /dev/null
}

failed=0
metrics="# TYPE homelab_health_probe_ok gauge"
probes=$(jq -r 'to_entries[] | [.key, .value.url // "-", .value.tcpPort // "-", (.value.expectStatus | join(",")), .value.caFile // "-", .value.timeoutSec] | @tsv' "$HEALTH_PROBES")
while IFS=$'\t' read -r name url port statuses ca limit; do
    [ -n "$name" ] || continue
    ok=1
    if [ "$url" != - ]; then
        probe_url "$url" "$statuses" "${ca#-}" "$limit" || ok=0
    else
        probe_tcp "$port" "$limit" || ok=0
    fi
    metrics+=$'\n'"homelab_health_probe_ok{probe=\"$name\"} $ok"
    if [ "$ok" -eq 0 ]; then
        failed=1
        echo "FAIL $name ($detail)"
    elif [ -z "$textfile" ]; then
        echo "OK   $name ($detail)"
    fi
done <<< "$probes"

if [ -n "$textfile" ]; then
    tmp=$(mktemp "$(dirname "$textfile")/.fleet-health.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    cat > "$tmp" << METRICS
$metrics
# TYPE homelab_health_check_timestamp_seconds gauge
homelab_health_check_timestamp_seconds $(date +%s)
METRICS
    chmod 0644 "$tmp"
    mv "$tmp" "$textfile"
    exit 0
fi

if units=$(systemctl --failed --no-legend --plain); then
    if [ -z "$units" ]; then
        echo "OK   systemd units"
    else
        failed=1
        while read -r unit _; do
            echo "FAIL unit $unit"
        done <<< "$units"
    fi
else
    failed=1
    echo "FAIL systemd units (systemctl failed)"
fi
exit "$failed"
