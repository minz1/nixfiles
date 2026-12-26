#!/usr/bin/env bash
set -euo pipefail

[ "$#" -eq 0 ] || {
    echo "usage: publisher-token-install" >&2
    exit 2
}

die() {
    echo "publisher-token-install: $*" >&2
    exit 1
}

user=closure-publisher
state=/var/lib/closure-publisher
repo=$(git rev-parse --show-toplevel)
sealed="$repo/secrets/closure-publisher.env"

[ -f "$sealed" ] || die "there is no secrets/closure-publisher.env; the owner adds ATTIC_PUBLISHER_TOKEN to it"
id -u "$user" > /dev/null 2>&1 || die "there is no user $user; turn on homelab.closurePublisher first"

umask 077
ram_base=$(find_ram_dir)
ram_dir=$(mktemp -d "${ram_base}/publisher-token.XXXXXX")
trap 'rm -rf -- "$ram_dir"' EXIT

sops decrypt --extract '["ATTIC_PUBLISHER_TOKEN"]' "$sealed" > "$ram_dir/token" \
    || die "could not read ATTIC_PUBLISHER_TOKEN from secrets/closure-publisher.env"
jq -Rse '
    rtrimstr("\n") | split(".") | select(length == 3) | .[1]
    | gsub("-"; "+") | gsub("_"; "/") | @base64d | fromjson
    | ."https://jwt.attic.rs/v1".caches | keys == ["broker-deploy"]
' "$ram_dir/token" > /dev/null 2>&1 || die "this is not an Attic token for the cache broker-deploy alone"

sudo install -d -o "$user" -g "$user" -m 0700 "$state"
sudo install -o "$user" -g "$user" -m 0400 "$ram_dir/token" "$state/attic-token"
echo "installed $state/attic-token"
