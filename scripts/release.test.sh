#!/usr/bin/env bash
set -euo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$work/bin"
PATH="$work/bin:$PATH"
git config --global user.name owner
git config --global user.email owner@test

cat > "$work/bin/fleet" << 'EOF'
case "$*" in
    hosts) printf '%s\n' minz-git-0 minz-obs-0 minz-pki-0 minz-unifi-0 ;;
    "hosts --role control-plane") echo minz-pki-0 ;;
    "hosts --role brokered") printf '%s' "${STUB_BROKERED:-}" ;;
    *) exit 99 ;;
esac
EOF
sed -i "1i #!$BASH" "$work/bin/fleet"
chmod +x "$work/bin/fleet"

ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/key"
ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/stranger"
export RELEASE_KEY="$work/key"
git init -q --bare -b main "$work/origin"
git clone -q "$work/origin" "$work/repo" 2> /dev/null
cd "$work/repo"
mkdir common
: > common/release-signers
git add .
git commit -qm one
git push -q origin HEAD:main

fail() {
    echo "FAIL: $1" >&2
    cat "$work/said" >&2
    exit 1
}
release() {
    rc=0
    bash "$scripts/release.sh" "$@" > "$work/said" 2>&1 || rc=$?
}
refused() {
    local code=$1 reason=$2 before after
    shift 2
    before=$(
        git ls-remote origin
        git tag
    )
    release "$@"
    after=$(
        git ls-remote origin
        git tag
    )
    [ "$rc" -eq "$code" ] || fail "$*: exit $rc, want $code"
    grep -qF -- "$reason" "$work/said" || fail "$*: want '$reason'"
    [ "$before" = "$after" ] || fail "$*: left a tag behind"
}
body() { git cat-file tag "broker-release/$1" | sed -e '1,/^$/d' -e '/^-----BEGIN/,$d'; }

refused 1 "has no release key yet" minz-unifi-0
printf 'owner namespaces="git" %s\n' "$(cut -d ' ' -f 1,2 "$work/key.pub")" > common/release-signers
refused 1 "uncommitted changes" minz-unifi-0
git commit -qam two
refused 1 "is not on origin/main" minz-unifi-0
git push -q origin HEAD:main

refused 2 "usage: release" --force minz-unifi-0
refused 1 "no host has the brokered role"
refused 1 "unknown host: minz-ghost-0" minz-ghost-0
refused 1 "minz-pki-0 is a control-plane host" minz-unifi-0 minz-pki-0
refused 1 "a host is named twice" minz-unifi-0 minz-unifi-0
RELEASE_KEY="$work/missing" refused 1 "no release key at $work/missing" minz-unifi-0
RELEASE_KEY="$work/stranger" refused 1 "not by a key in common/release-signers" minz-unifi-0

release minz-unifi-0 minz-git-0
[ "$rc" -eq 0 ] || fail "the first release failed"
first=$(git rev-parse HEAD)
[ "$(body 1)" = '{"allow_older":false,"commit":"'"$first"'","hosts":["minz-git-0","minz-unifi-0"],"seq":1}' ] \
    || fail "the first tag says $(body 1)"
[ "$(git cat-file -t broker-release/1)" = tag ] || fail "the tag isn't annotated"
[ "$(git ls-remote origin refs/tags/broker-release/1 | cut -f 1)" = "$(git rev-parse broker-release/1)" ] \
    || fail "origin has another tag"

for number in 2 3 4 5 6 7 8 9; do
    git push -q origin "broker-release/1:refs/tags/broker-release/$number"
done
git commit -q --allow-empty -m three
git push -q origin HEAD:main
export STUB_BROKERED=$'minz-obs-0\nminz-unifi-0\n'
release
[ "$rc" -eq 0 ] || fail "the release for every brokered host failed"
body 10 | jq -e '.seq == 10 and .hosts == ["minz-obs-0", "minz-unifi-0"]' > /dev/null || fail "release 10 says $(body 10)"

git checkout -q "$first"
refused 1 "use --allow-older to go back" minz-unifi-0
release --allow-older minz-unifi-0
[ "$rc" -eq 0 ] || fail "the older release failed"
body 11 | jq -e --arg commit "$first" '.allow_older and .commit == $commit' > /dev/null || fail "release 11 says $(body 11)"

git -c tag.gpgSign=false tag -a -m stale broker-release/12
refused 1 "exists here but not on origin" --allow-older minz-unifi-0
git tag -d broker-release/12 > /dev/null

printf '#!%s\nexit 1\n' "$BASH" > "$work/origin/hooks/pre-receive"
chmod +x "$work/origin/hooks/pre-receive"
refused 1 "origin refused broker-release/12" --allow-older minz-unifi-0
rm "$work/origin/hooks/pre-receive"
git push -q origin HEAD:refs/tags/broker-release/next
refused 1 "unexpected release tag" --allow-older minz-unifi-0

echo "release: all tests passed"
