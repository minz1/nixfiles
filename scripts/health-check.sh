#!/usr/bin/env bash
set -uo pipefail

restart_threshold="${HEALTH_RESTART_THRESHOLD:-5}"
if [[ ! "$restart_threshold" =~ ^[0-9]{1,9}$ ]]; then
    echo "Invalid HEALTH_RESTART_THRESHOLD: $restart_threshold" >&2
    exit 1
fi
failed=()

check_host() {
    local host="$1" target out rc=0
    target=$(fleet target "$host") || return 1
    out=$(
        ssh -o BatchMode=yes -o ConnectTimeout=5 "$target" bash -s -- "$restart_threshold" << 'REMOTE'
set -uo pipefail
restart_threshold="$1"
unhealthy=0
health_rc=0
health=$(fleet-health < /dev/null 2>&1) || health_rc=$?
if [ "$health_rc" -ne 0 ]; then
  unhealthy=1
  echo "  fleet-health: exit $health_rc"
  while IFS= read -r line; do
    case "$line" in
      "" | "OK "*) ;;
      *) echo "  $line" ;;
    esac
  done <<< "$health"
fi
if units=$(systemctl list-units --type=service --no-legend --plain --state=running,activating); then
  while read -r unit _; do
    [ -n "$unit" ] || continue
    if ! restarts=$(systemctl show "$unit" -p NRestarts --value < /dev/null 2> /dev/null); then
      unhealthy=1
      echo "  could not inspect restarts: $unit"
      continue
    fi
    if [[ ! "$restarts" =~ ^[0-9]{1,9}$ ]]; then
      unhealthy=1
      echo "  invalid restart count: $unit: ${restarts:-empty}"
      continue
    fi
    if (( 10#$restarts > 10#$restart_threshold )); then
      unhealthy=1
      echo "  crash-looping: $unit: $restarts restarts"
    fi
  done <<< "$units"
else
  unhealthy=1
  echo "  could not list services"
fi
exit "$unhealthy"
REMOTE
    ) || rc=$?

    case "$rc" in
        0)
            echo "==> ${host}: OK"
            return 0
            ;;
        255) echo "==> ${host}: unreachable" ;;
        *) echo "==> ${host}: UNHEALTHY" ;;
    esac
    [ -z "$out" ] || echo "$out"
    return 1
}

check_vm_targets() {
    local target response parsed total down
    target=$(fleet target minz-obs-0) || return 1
    response=$(
        ssh -o BatchMode=yes -o ConnectTimeout=5 "$target" bash -s << 'REMOTE'
curl -fsS --noproxy '*' --max-time 5 'http://127.0.0.1:9090/api/v1/query?query=up'
REMOTE
    ) || {
        echo "  VictoriaMetrics query failed"
        return 1
    }
    if ! parsed=$(
        jq -ser '
            if length != 1 then
                error("document_count")
            else
                .[0]
                | if (type != "object") or .status != "success" or (.data.resultType // "") != "vector" or (.data.result | type) != "array" then
                    error("invalid_response")
                  elif (.data.result | length) == 0 then
                    error("empty_targets")
                  elif any(.data.result[]; (.value | type) != "array" or (.value | length) != 2 or (.value[0] | type) != "number" or (.value[1] | type) != "string") then
                    error("malformed_sample")
                  else
                    [(.data.result | length), ([.data.result[] | select(.value[1] != "1")] | length)] | @tsv
                  end
            end
        ' <<< "$response" 2> /dev/null
    ); then
        echo "  VictoriaMetrics returned invalid or empty target data"
        return 1
    fi
    IFS=$'\t' read -r total down <<< "$parsed"
    if [ "$down" -ne 0 ]; then
        echo "  VictoriaMetrics has $down of $total scrape target(s) down"
        return 1
    fi
    echo "  all $total scrape targets up"
}

if ! hosts=$(fleet hosts) || [ -z "$hosts" ]; then
    echo "Failed to enumerate fleet hosts." >&2
    exit 1
fi

while IFS= read -r host; do
    [ -n "$host" ] || continue
    check_host "$host" || failed+=("$host")
done <<< "$hosts"

echo "==> VictoriaMetrics scrape targets"
check_vm_targets || failed+=("vm-targets")

if [ "${#failed[@]}" -gt 0 ]; then
    echo "Failed: ${failed[*]}" >&2
    exit 1
fi

echo "All hosts healthy."
