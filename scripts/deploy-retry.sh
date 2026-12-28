#!/usr/bin/env bash
set -euo pipefail
repo=$(git rev-parse --show-toplevel)
host="$1"
attempts="${2:-3}"

wait_remote_idle() {
    local deadline=$((SECONDS + 600)) rc idle_target
    idle_target=$(fleet target "$host") || return 1
    while :; do
        rc=0
        ssh -o BatchMode=yes -o ConnectTimeout=5 "$idle_target" pgrep -x activate > /dev/null 2>&1 || rc=$?
        [ "$rc" -eq 1 ] && return 0
        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "${host}: activate still running or host unreachable after 600s" >&2
            return 1
        fi
        sleep 10
    done
}

for ((i = 1; i <= attempts; i++)); do
    if deploy --skip-checks "${repo}#${host}"; then
        exit 0
    fi
    echo "deploy of ${host} failed (attempt ${i}/${attempts})" >&2
    [ "$i" -lt "$attempts" ] || break
    sleep 15
    wait_remote_idle || exit 1
done
false
