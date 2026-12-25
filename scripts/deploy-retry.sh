#!/usr/bin/env bash
set -euo pipefail
repo=$(git rev-parse --show-toplevel)
host="$1"
attempts="${2:-3}"
target=""
txn_bin=""
txn_id=""
keep_lock=0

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

remote() {
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 "$target" "$@"
}

valid_txn_bin() {
    local LC_ALL=C
    [[ $1 =~ ^/nix/store/[0-9a-z]+-[A-Za-z0-9+._=-]+/bin/deploy-txn$ && $1 != *..* ]]
}

valid_txn_id() {
    local LC_ALL=C
    [[ $1 =~ ^own_[0-9a-hjkmnp-tv-z]{26}$ ]]
}

find_deploy_txn() {
    remote bash -s << 'REMOTE'
if bin=$(readlink -e /run/current-system/sw/bin/deploy-txn); then
    echo "$bin"
elif [ -e /etc/deploy-txn/config.json ] || [ -L /etc/deploy-txn/config.json ]; then
    exit 3
fi
REMOTE
}

pushed_commit() {
    local changes head
    changes=$(git -C "$repo" status --porcelain) || return 0
    [ -z "$changes" ] || return 0
    head=$(git -C "$repo" rev-parse --verify HEAD) || return 0
    git -C "$repo" merge-base --is-ancestor "$head" origin/main 2> /dev/null || return 0
    echo "$head"
}

acquire_lock() {
    local i rc=1 bin out commit
    target=$(fleet target "$host") || exit 1
    commit=$(pushed_commit)
    for ((i = 1; i <= attempts; i++)); do
        rc=0
        bin=$(find_deploy_txn) || rc=$?
        if [ "$rc" -eq 3 ]; then
            echo "${host}: has /etc/deploy-txn/config.json but no deploy-txn in the system path; not deploying without the lock" >&2
            exit 1
        elif [ "$rc" -ne 0 ]; then
            echo "${host}: could not check for deploy-txn (exit ${rc}, attempt ${i}/${attempts})" >&2
            rc=1
        elif [ -z "$bin" ]; then
            return 0
        elif ! valid_txn_bin "$bin"; then
            echo "${host}: unexpected deploy-txn path: ${bin}" >&2
            exit 1
        else
            out=$(remote "sudo -n '${bin}' begin --owner${commit:+ --commit ${commit}}") || rc=$?
            case "$rc" in
                0)
                    if ! txn_id=$(jq -er .id <<< "$out") || ! valid_txn_id "$txn_id"; then
                        txn_id=""
                        echo "${host}: deploy-txn begin returned no owner transaction ID; check with: ssh ${target} sudo deploy-txn show" >&2
                        exit 1
                    fi
                    txn_bin=$bin
                    return 0
                    ;;
                69)
                    echo "${host}: deploy-txn needs the owner; not deploying." >&2
                    echo "  1. inspect:  ssh ${target} sudo deploy-txn show" >&2
                    echo "  2. fix the host, then: ssh ${target} sudo deploy-txn takeover" >&2
                    echo "  3. release the lock takeover took: ssh ${target} sudo deploy-txn end --failed <id it printed>" >&2
                    exit 69
                    ;;
                75)
                    echo "${host}: deploy lock is busy (attempt ${i}/${attempts})" >&2
                    ;;
                255)
                    echo "${host}: ssh failed while taking the deploy lock (attempt ${i}/${attempts})" >&2
                    rc=1
                    ;;
                *)
                    echo "${host}: deploy-txn begin failed (exit ${rc}); not deploying" >&2
                    exit "$rc"
                    ;;
            esac
        fi
        [ "$i" -lt "$attempts" ] || break
        sleep 15
    done
    if [ "$rc" -eq 75 ]; then
        echo "${host}: giving up. See who holds the lock: ssh ${target} sudo deploy-txn show" >&2
        echo "  Wait for it, or release a leftover owner lock: ssh ${target} sudo deploy-txn end --failed <own_ id>" >&2
    fi
    exit "$rc"
}

report_held() {
    echo "${host}: deploy lock ${txn_id} is still held. Check the host, then release it with:" >&2
    echo "  ssh ${target} sudo deploy-txn end --failed ${txn_id}" >&2
}

release_lock() {
    local deploy_rc=$1 flag="" i rc=0
    if [ "$deploy_rc" -ne 0 ]; then
        flag=" --failed"
        if [ "$keep_lock" -eq 0 ]; then
            echo "${host}: checking for a remote activation before releasing deploy lock ${txn_id}; interrupt again to leave it held" >&2
            wait_remote_idle || keep_lock=1
        fi
        if [ "$keep_lock" -eq 1 ]; then
            report_held
            return 1
        fi
    fi
    for ((i = 1; i <= 3; i++)); do
        rc=0
        remote "sudo -n '${txn_bin}' end${flag} ${txn_id}" > /dev/null || rc=$?
        [ "$rc" -eq 0 ] && return 0
        [ "$rc" -eq 75 ] || [ "$rc" -eq 255 ] || break
        [ "$i" -lt 3 ] && sleep 5
    done
    echo "${host}: deploy-txn end failed (exit ${rc})" >&2
    [ "$deploy_rc" -ne 0 ] || echo "${host}: the deploy itself succeeded" >&2
    report_held
    return "$rc"
}

on_exit() {
    local rc=$? release_rc=0
    trap - EXIT HUP INT TERM
    release_lock "$rc" || release_rc=$?
    [ "$rc" -ne 0 ] || rc=$release_rc
    exit "$rc"
}

on_signal() {
    trap - EXIT HUP INT TERM
    release_lock 1 || true
    kill -s "$1" "$$"
}

control_plane=$(fleet hosts --role control-plane)
if ! grep -qxF -- "$host" <<< "$control_plane"; then
    acquire_lock
fi

deploy_args=(--skip-checks)
if [ -n "$txn_id" ]; then
    trap on_exit EXIT
    trap 'on_signal HUP' HUP
    trap 'on_signal INT' INT
    trap 'on_signal TERM' TERM
    deploy_args+=(--sudo "sudo DEPLOY_TXN_ID=${txn_id} -u")
fi

for ((i = 1; i <= attempts; i++)); do
    if deploy "${deploy_args[@]}" "${repo}#${host}"; then
        exit 0
    fi
    echo "deploy of ${host} failed (attempt ${i}/${attempts})" >&2
    [ "$i" -lt "$attempts" ] || break
    sleep 15
    if ! wait_remote_idle; then
        keep_lock=1
        exit 1
    fi
done
false
