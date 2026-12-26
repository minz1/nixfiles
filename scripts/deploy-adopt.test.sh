#!/usr/bin/env bash
set -euo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1 STUB_WORK="$work"
mkdir -p "$HOME" "$work/bin"
PATH="$work/bin:$PATH"
git config --global user.name owner
git config --global user.email owner@test

host=minz-unifi-0
id=own_0123456789abcdefghjkmnpqrs
digest=$(printf envelope | sha256sum | cut -d ' ' -f 1)
system="/nix/store/$(printf '%032d' 0)-nixos-system-$host-26.05.20260101.abcdef0"
export STUB_ID=$id

cat > "$work/bin/fleet" << 'EOF'
case "$*" in
    "hosts --role control-plane") echo minz-pki-0 ;;
    "host broker-ui") echo minz-broker-0 ;;
    "target minz-ghost-0") exit 1 ;;
    "target "*) echo "minz1@$2" ;;
    *) exit 99 ;;
esac
EOF
cat > "$work/bin/ssh" << 'EOF'
while [ "$1" = -o ]; do shift 2; done
where=$1
shift
command="$*"
echo "$where: $command" >> "$STUB_WORK/log"
case "$command" in
    "sudo -n broker-release-manifest "*)
        cat "$STUB_WORK/manifest"
        exit "${STUB_MANIFEST_RC:-0}"
        ;;
    "readlink -e "*) echo "${STUB_BIN-/nix/store/abc123-deploy-txn-0.1.0/bin/deploy-txn}" ;;
    *" begin --owner")
        [ "${STUB_BEGIN_RC:-0}" -eq 0 ] || exit "$STUB_BEGIN_RC"
        echo "{\"id\":\"$STUB_ID\"}"
        ;;
    *" adopt "*)
        cat > "$STUB_WORK/adopted"
        exit "${STUB_ADOPT_RC:-0}"
        ;;
    "sudo -n bash -s -- "*)
        cat > "$STUB_WORK/remote"
        exit "${STUB_SWITCH_RC:-0}"
        ;;
    *" end --failed "*) exit "${STUB_FAIL_RC:-0}" ;;
    *" end "*) exit "${STUB_END_RC:-0}" ;;
    *) exit 99 ;;
esac
EOF
sed -i "1i #!$BASH" "$work"/bin/*
chmod +x "$work"/bin/*

fail() {
    echo "FAIL: $1" >&2
    cat "$work/log" "$work/said" >&2
    exit 1
}
adopt() {
    : > "$work/log"
    rm -f "$work/adopted" "$work/remote"
    rc=0
    bash "$scripts/deploy-adopt.sh" "$@" > "$work/said" 2>&1 || rc=$?
}
expect() {
    [ "$rc" -eq "$1" ] || fail "exit $rc, want $1: $2"
    grep -qF -- "$2" "$work/said" || fail "want '$2'"
}
untouched() {
    ! grep -q "^minz1@$host: sudo" "$work/log" || fail "it touched the target: $1"
}
verbs() { sed -nE "s/^minz1@$host: sudo -n '?[^ ]*deploy-txn'? ([a-z]+( --failed)?).*/\1/p; s/^minz1@$host: sudo -n bash .*/switch/p" "$work/log" | paste -sd ' '; }

ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/key"
ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/stranger"
git init -q --bare -b main "$work/origin"
git clone -q "$work/origin" "$work/repo" 2> /dev/null
cd "$work/repo"
mkdir common
: > common/release-signers
git add .
git commit -qm one
adopt "$host" 1
expect 1 "has no release key yet"
printf 'owner namespaces="git" %s\n' "$(cut -d ' ' -f 1,2 "$work/key.pub")" > common/release-signers
git commit -qam two
git push -q origin HEAD:main

sign() {
    git -c gpg.format=ssh -c user.signingKey="$1" tag -s -m "{}" "broker-release/$2" "$3"
    git push -q origin "broker-release/$2"
    git tag -d "broker-release/$2" > /dev/null
}
sign "$work/key" 1 HEAD
sign "$work/stranger" 2 HEAD
git commit -q --allow-empty -m aside
sign "$work/key" 3 HEAD
git reset -q --hard HEAD~1

commit=$(git rev-parse HEAD)
object=$(git ls-remote origin refs/tags/broker-release/1 | cut -f 1)
manifest() {
    jq -cn --arg host "$host" --arg commit "$commit" --arg tag "$object" --arg system "$system" "
        {key_id: \"k\", manifest: {host: \$host, release_seq: 1, commit: \$commit, tag_object: \$tag, toplevel: \$system}, signature: \"s\"}
        | $1" > "$work/envelope"
    {
        echo "$digest"
        cat "$work/envelope"
    } > "$work/manifest"
}
manifest .

for bad in "" "$host" "$host 0" "$host 1x" "$host;id 1"; do
    read -ra words <<< "$bad"
    adopt "${words[@]}"
    expect 2 "usage: deploy-adopt"
done
adopt minz-pki-0 1
expect 1 "is a control-plane host"
adopt "$host" 9
expect 1 "broker-release/9 can't be fetched"
adopt "$host" 2
expect 1 "is not signed by a key in common/release-signers"
adopt "$host" 3
expect 1 "is not on origin/main"
untouched "a bad release"

for change in '.manifest.host = "minz-obs-0"' '.manifest.release_seq = 2' '.manifest.commit = "0"' '.manifest.tag_object = "0"'; do
    manifest "$change"
    adopt "$host" 1
    expect 1 "is not for broker-release/1 and $host"
    untouched "$change"
done
manifest '.manifest.toplevel = "/nix/store/x; id"'
adopt "$host" 1
expect 1 "unexpected system"
echo nonsense > "$work/manifest"
adopt "$host" 1
expect 1 "gave no manifest digest"
STUB_MANIFEST_RC=1 adopt "$host" 1
expect 1 "the broker has no manifest of release 1"
untouched "no manifest"
manifest .

STUB_BIN="/nix/store/x'; id" adopt "$host" 1
expect 1 "unexpected deploy-txn path"
STUB_BEGIN_RC=75 adopt "$host" 1
expect 1 "gave no deploy lock"
[ "$(verbs)" = begin ] || fail "a busy host: $(verbs)"
STUB_ID="own_1; id" adopt "$host" 1
expect 1 "unexpected transaction ID"
[ "$(verbs)" = begin ] || fail "a strange ID: $(verbs)"

adopt "$host" 1
expect 0 "$host runs release 1"
[ "$(verbs)" = "begin adopt switch end" ] || fail "the wrong steps: $(verbs)"
cmp "$work/adopted" "$work/envelope" || fail "the target got another envelope"
grep -qF "adopt $id $digest" "$work/log" || fail "adopt has other arguments"
grep -qF "sudo -n bash -s -- $id $system" "$work/log" || fail "the switch has other arguments"
[ "$(grep -E '^(switch|nix-env) ' "$work/remote" | cut -d ' ' -f 1,2 | paste -sd ' ')" = "switch test nix-env --profile switch boot" ] \
    || fail "the switch has other steps"

STUB_ADOPT_RC=65 adopt "$host" 1
expect 1 "didn't adopt the release"
[ "$(verbs)" = "begin adopt end --failed" ] || fail "a refused manifest: $(verbs)"
STUB_SWITCH_RC=4 adopt "$host" 1
expect 1 "the switch failed on $host (exit 4)"
[ "$(verbs)" = "begin adopt switch end --failed" ] || fail "a failed switch: $(verbs)"
STUB_SWITCH_RC=255 adopt "$host" 1
expect 1 "lost the connection"
grep -qF "deploy lock $id is still held" "$work/said" || fail "a lost connection doesn't name the lock"
[ "$(verbs)" = "begin adopt switch" ] || fail "a lost connection: $(verbs)"
STUB_ADOPT_RC=65 STUB_FAIL_RC=75 adopt "$host" 1
expect 1 "deploy lock $id is still held"
STUB_END_RC=255 adopt "$host" 1
expect 1 "the switch succeeded, but deploy-txn end failed on $host"
grep -qF "deploy lock $id is still held" "$work/said" || fail "a failed end doesn't name the lock"
[ "$(verbs)" = "begin adopt switch end" ] || fail "a failed end after switch: $(verbs)"

host=minz-media-0
system="/nix/store/$(printf '%032d' 0)-nixos-system-$host-lxc-26.05.20260101.abcdef0"
manifest .
adopt "$host" 1
expect 0 "$host runs release 1"
[ "$(verbs)" = "begin adopt switch end" ] || fail "a container host: $(verbs)"

echo "deploy-adopt: all tests passed"
