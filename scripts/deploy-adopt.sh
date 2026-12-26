#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 2 ] || ! [[ $1 =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ && $2 =~ ^[1-9][0-9]{0,14}$ ]]; then
    echo "usage: deploy-adopt <host> <release number>" >&2
    exit 2
fi
host=$1
seq=$2
tag="broker-release/$seq"
txn_bin=""
txn_id=""
outcome=failed

die() {
    echo "deploy-adopt: $*" >&2
    exit 1
}

on() {
    local where=$1
    shift
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 "$where" "$@"
}

repo=$(git rev-parse --show-toplevel)
signers="$repo/common/release-signers"
[ -s "$signers" ] || die "common/release-signers has no release key yet"
target=$(fleet target "$host")
control_plane=$(fleet hosts --role control-plane)
! grep -qxF -- "$host" <<< "$control_plane" || die "$host is a control-plane host, which has no brokered deploys"
broker=$(fleet target "$(fleet host broker-ui)")

git -C "$repo" fetch --quiet --no-tags origin "+refs/heads/main:refs/remotes/origin/main" "refs/tags/$tag:refs/tags/$tag" \
    || die "$tag can't be fetched, or it differs from the local one"
git -C "$repo" -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$signers" verify-tag "$tag" \
    || die "$tag is not signed by a key in common/release-signers"
tag_object=$(git -C "$repo" rev-parse --verify "refs/tags/$tag")
commit=$(git -C "$repo" rev-parse --verify "refs/tags/$tag^{commit}")
git -C "$repo" merge-base --is-ancestor "$commit" refs/remotes/origin/main || die "$commit is not on origin/main"

stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
on "$broker" sudo -n broker-release-manifest "$host" "$seq" > "$stage/said" \
    || die "the broker has no manifest of release $seq for $host"
{
    IFS= read -r digest
    cat > "$stage/envelope"
} < "$stage/said"
[[ $digest =~ ^[0-9a-f]{64}$ ]] || die "the broker gave no manifest digest"
toplevel=$(jq -er --arg host "$host" --argjson seq "$seq" --arg commit "$commit" --arg tag "$tag_object" '
    .manifest
    | select(.host == $host and .release_seq == $seq and .commit == $commit and .tag_object == $tag)
    | .toplevel
' "$stage/envelope") || die "the broker's manifest is not for $tag and $host"
[[ $toplevel =~ ^/nix/store/[0-9a-df-np-sv-z]{32}-nixos-system-${host}-(lxc-)?[0-9][A-Za-z0-9.]*$ ]] || die "unexpected system: $toplevel"

echo "$tag: $(git -C "$repo" log -1 --format='%h %s' "$commit")"
echo "$host: $toplevel"

txn_bin=$(on "$target" readlink -e /run/current-system/sw/bin/deploy-txn) || die "$host has no deploy-txn"
[[ $txn_bin =~ ^/nix/store/[0-9a-z]+-[A-Za-z0-9+._=-]+/bin/deploy-txn$ ]] || die "unexpected deploy-txn path: $txn_bin"

begun=$(on "$target" "sudo -n '$txn_bin' begin --owner") \
    || die "$host gave no deploy lock; see who holds it: ssh $target sudo deploy-txn show"
txn_id=$(jq -er .id <<< "$begun") || die "deploy-txn begin returned no transaction ID"
[[ $txn_id =~ ^own_[0-9a-hjkmnp-tv-z]{26}$ ]] || die "deploy-txn begin returned an unexpected transaction ID"

finish() {
    local rc=$?
    trap - EXIT HUP INT TERM
    rm -rf -- "$stage"
    if [ "$outcome" = failed ]; then
        if ! on "$target" "sudo -n '$txn_bin' end --failed $txn_id" > /dev/null; then
            outcome=held
        fi
        [ "$rc" -ne 0 ] || rc=1
    fi
    if [ "$outcome" = held ]; then
        echo "deploy-adopt: deploy lock $txn_id is still held on $host. Check the host, then release it with:" >&2
        echo "  ssh $target sudo deploy-txn end --failed $txn_id" >&2
        [ "$rc" -ne 0 ] || rc=1
    fi
    exit "$rc"
}
trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

on "$target" "sudo -n '$txn_bin' adopt $txn_id $digest" < "$stage/envelope" \
    || die "$host didn't adopt the release; its system is unchanged"

outcome=held
rc=0
on "$target" sudo -n bash -s -- "$txn_id" "$toplevel" << 'REMOTE' || rc=$?
set -euo pipefail
export DEPLOY_TXN_ID=$1
toplevel=$2
log=$(mktemp /run/deploy-adopt.XXXXXX)
switch() {
    local rc=0
    "$toplevel/bin/switch-to-configuration" "$1" > "$log" 2>&1 || rc=$?
    cat "$log" || true
    return "$rc"
}
trap 'rm -f "$log"' EXIT
switch test
nix-env --profile /nix/var/nix/profiles/system --set "$toplevel"
switch boot
REMOTE
[ "$rc" -ne 255 ] || die "lost the connection to $host during the switch"
if [ "$rc" -ne 0 ]; then
    outcome=failed
    die "the switch failed on $host (exit $rc)"
fi
on "$target" "sudo -n '$txn_bin' end $txn_id" > /dev/null || die "the switch succeeded, but deploy-txn end failed on $host"
outcome=ended
echo "$host runs release $seq"
