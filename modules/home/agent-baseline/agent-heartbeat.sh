set -euo pipefail

dir=/var/lib/agent-heartbeat

usage() {
    printf 'usage: agent-heartbeat beat <loop> [max-age-seconds] | stop <loop> | event <name>\n' >&2
    exit 2
}

valid_name() {
    [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,47}$ ]]
}

publish() {
    local file="$1" body="$2" tmp
    tmp="$(mktemp "$dir/.tmp.XXXXXX")"
    printf '%s' "$body" > "$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$dir/$file"
}

cmd="${1:-}"
name="${2:-}"
[ -n "$cmd" ] && [ -n "$name" ] || usage
valid_name "$name" || usage

if [ ! -d "$dir" ] || [ ! -w "$dir" ]; then
    if [ "$cmd" = event ]; then
        exit 0
    fi
    printf 'agent-heartbeat: %s is not set up on this host; enable homelab.agentHeartbeat\n' "$dir" >&2
    exit 1
fi

user="$(id -un)"
now="$(date +%s)"

case "$cmd" in
    beat | stop)
        armed=1
        max_age="${3:-10800}"
        [[ "$max_age" =~ ^[0-9]+$ ]] || usage
        if [ "$cmd" = stop ]; then
            armed=0
        fi
        labels="user=\"$user\",loop=\"$name\""
        publish "$user-loop-$name.prom" "agent_heartbeat_armed{$labels} $armed
agent_heartbeat_last_seconds{$labels} $now
agent_heartbeat_max_age_seconds{$labels} $max_age
"
        ;;
    event)
        cat > /dev/null || true
        publish "$user-event-$name.prom" "agent_hook_event_last_seconds{user=\"$user\",event=\"$name\"} $now
"
        ;;
    *)
        usage
        ;;
esac
