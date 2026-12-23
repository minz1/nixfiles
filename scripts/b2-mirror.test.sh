#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

src="$work/rustfs/backups"
state="$work/rustfs/tofu-state"
dst="$work/b2/minz-homelab-backups"
export RCLONE_CONFIG="$work/rclone.conf"
export B2_MIRROR_OVERRIDE_FLAG="$work/allow-deletes"
cat > "$RCLONE_CONFIG" << CONF
[rustfs]
type = alias
remote = $work/rustfs

[b2]
type = alias
remote = $work/b2
CONF

fail() {
    echo "FAIL: $1" >&2
    cat "$work/log" >&2
    exit 1
}
run() { bash "$here/b2-mirror.sh" > "$work/log" 2>&1; }
ok() { run || fail "$1"; }
refused() {
    ! run || fail "$1: exit 0"
    grep -qF -- "$2" "$work/log" || fail "$1: missing '$2'"
}
count() { find "$1" -type f | wc -l; }

fill() {
    local repo="$1" packs="$2" i
    mkdir -p "$src/$repo/data" "$src/$repo/keys"
    echo cfg > "$src/$repo/config"
    echo key > "$src/$repo/keys/k1"
    for ((i = 0; i < packs; i++)); do echo pack > "$src/$repo/data/p$i"; done
}

reset() {
    rm -rf "$work/rustfs" "$work/b2" "$B2_MIRROR_OVERRIDE_FLAG"
    mkdir -p "$dst/tofu-state" "$state/infra" "$state/app"
    echo infra > "$state/infra/terraform.tfstate"
    echo app > "$state/app/terraform.tfstate"
    fill host-a/big 40
    fill host-b/small 3
    ok "initial mirror"
}

reset
total="$(count "$dst")"
[ "$total" -eq "$(($(count "$src") + 2))" ] || fail "initial mirror is incomplete"

rm "$src/host-a/big/data/p0"
echo new > "$src/host-a/big/data/new"
echo lock > "$state/infra/terraform.tfstate.tflock"
ok "normal prune"
[ ! -e "$dst/host-a/big/data/p0" ] || fail "prune not mirrored"
[ ! -e "$dst/tofu-state/infra/terraform.tfstate.tflock" ] || fail "lock file mirrored"

reset
rm -rf "$src"
refused "missing source" "source cannot be listed"
[ "$(count "$dst")" -eq "$total" ] || fail "missing source changed the destination"
mkdir -p "$src"
refused "empty source" "source is empty"
touch "$B2_MIRROR_OVERRIDE_FLAG"
refused "empty source with override" "source is empty"
[ "$(count "$dst")" -eq "$total" ] || fail "empty source changed the destination"

reset
rm "$src"/host-a/big/data/p{1,2,3}?
refused "large drop" "object count is more than 25% below"
[ "$(count "$dst")" -eq "$total" ] || fail "large drop changed the destination"

reset
head -c 100000 /dev/zero > "$src/host-a/big/data/large"
ok "large file"
rm "$src/host-a/big/data/large"
refused "byte drop" "size is more than 25% below"
[ -e "$dst/host-a/big/data/large" ] || fail "byte drop deleted"

reset
rm -rf "$src/host-b"
refused "one repository wiped" "must never disappear"
[ -e "$dst/host-b/small/config" ] || fail "wiped repository was deleted"

reset
mv "$src/host-b/small/keys/k1" "$src/host-b/small/keys/k2"
rm "$src"/host-b/small/data/*
echo fresh > "$src/host-b/small/data/fresh"
refused "repository re-initialised" "must never disappear"
[ -e "$dst/host-b/small/keys/k1" ] || fail "old key was deleted"

reset
rm "$state/app/terraform.tfstate"
echo other > "$state/app/other"
refused "state file gone" "must never disappear"
[ -e "$dst/tofu-state/app/terraform.tfstate" ] || fail "state was deleted"

reset
fill host-c/churn 1600
fill host-d/keep 6000
ok "bulk mirror"
rm "$src/host-c/churn/data/"*
refused "too many deletions" "1600 deletions exceed the limit of 1500"
[ -e "$dst/host-c/churn/data/p0" ] || fail "over-limit deletions ran"

touch "$B2_MIRROR_OVERRIDE_FLAG"
ok "override"
[ ! -e "$B2_MIRROR_OVERRIDE_FLAG" ] || fail "override flag survived"
[ ! -e "$dst/host-c/churn/data/p0" ] || fail "override did not delete"
rm -rf "$src/host-b"
refused "override is one-shot" "must never disappear"

echo "PASS"
