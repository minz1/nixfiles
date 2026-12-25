#!/usr/bin/env bash
set -euo pipefail

scripts="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
log="$work/log"
export STUB_WORK="$work"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$work/bin"
PATH="$work/bin:$PATH"

bin=/nix/store/abc123-deploy-txn-0.1.0/bin/deploy-txn
id=own_0123456789abcdefghjkmnpqrs

cat > "$work/bin/fleet" << 'EOF'
#!/usr/bin/env bash
case "$1" in
    hosts) printf '%s\n' minz-attic-0 minz-authentik-0 minz-broker-0 minz-home-nix-0 minz-pki-0 ;;
    target) echo "minz1@$2.test" ;;
    *) exit 99 ;;
esac
EOF
cat > "$work/bin/ssh" << 'EOF'
#!/usr/bin/env bash
opts=""
while [ "$1" = -o ]; do opts="${opts} $2"; shift 2; done
shift
command="$*"
echo "ssh $command" >> "$STUB_WORK/log"
next() {
    local n=0 values
    [ ! -f "$STUB_WORK/$1" ] || n=$(< "$STUB_WORK/$1")
    echo $((n + 1)) > "$STUB_WORK/$1"
    read -ra values <<< "$2"
    [ "$n" -lt "${#values[@]}" ] || n=$((${#values[@]} - 1))
    echo "${values[$n]}"
}
case "$command" in
    "bash -s")
        echo "$opts" > "$STUB_WORK/probe_opts"
        cat > "$STUB_WORK/probe"
        [ -z "${STUB_BIN:-}" ] || echo "$STUB_BIN"
        exit "$(next probes "${STUB_PROBE_RC:-0}")"
        ;;
    "pgrep -x activate") exit 1 ;;
    *" begin --owner"*)
        rc=$(next begins "${STUB_BEGIN_RC:-0}")
        [ "$rc" -ne 0 ] || echo "{\"id\":\"${STUB_ID}\",\"owner\":\"owner\"}"
        exit "$rc"
        ;;
    *" end "*) exit "$(next ends "${STUB_END_RC:-0}")" ;;
esac
exit 99
EOF
cat > "$work/bin/deploy" << 'EOF'
#!/usr/bin/env bash
printf 'deploy' >> "$STUB_WORK/log"
printf ' [%s]' "$@" >> "$STUB_WORK/log"
printf '\n' >> "$STUB_WORK/log"
if [ -n "${STUB_SIGNAL:-}" ]; then
    kill -s "$STUB_SIGNAL" "$PPID"
    exit 1
fi
n=0
[ ! -f "$STUB_WORK/deploys" ] || n=$(< "$STUB_WORK/deploys")
echo $((n + 1)) > "$STUB_WORK/deploys"
[ "$n" -ge "${STUB_DEPLOY_FAILURES:-0}" ]
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/bin/sleep"
for stub in "$work"/bin/*; do
    sed -i "1s|.*|#!$BASH|" "$stub"
    chmod +x "$stub"
done

repo="$work/repo"
git init -q -b main "$repo"
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
git -C "$repo" update-ref refs/remotes/origin/main HEAD
sha=$(git -C "$repo" rev-parse HEAD)

fail() {
    echo "FAIL: $1" >&2
    cat "$log" "$work/err" >&2
    exit 1
}
reset() {
    rm -f "$log" "$work/err" "$work/probe" "$work/probe_opts" "$work/probes" "$work/begins" "$work/ends" "$work/deploys"
    : > "$log"
    unset STUB_BIN STUB_PROBE_RC STUB_BEGIN_RC STUB_END_RC STUB_DEPLOY_FAILURES STUB_SIGNAL
    export STUB_ID="$id"
}
run() {
    rc=0
    { (cd "$repo" && bash "$scripts/deploy-retry.sh" "$@") > /dev/null 2> "$work/err" || rc=$?; } 2> /dev/null
}
count() { grep -c -- "$1" "$log" || true; }
has() { grep -qF -- "$1" "$log"; }
said() { grep -qF -- "$1" "$work/err"; }
line_of() { grep -nF -- "$1" "$log" | head -n1 | cut -d: -f1; }
expect_rc() { [ "$rc" -eq "$1" ] || fail "$2: exit $rc, want $1"; }

plain_deploy() { printf 'deploy [--skip-checks] [%s#%s]' "$(git -C "$repo" rev-parse --show-toplevel)" "$1"; }

reset
export STUB_BIN="$bin"
run minz-pki-0
expect_rc 0 "control plane"
[ "$(cat "$log")" = "$(plain_deploy minz-pki-0)" ] || fail "control plane: touched the target before or after deploying"

reset
run minz-obs-0
expect_rc 0 "unbrokered"
[ "$(cat "$log")" = "ssh bash -s"$'\n'"$(plain_deploy minz-obs-0)" ] || fail "unbrokered: more than a probe and a plain deploy"
grep -qF /run/current-system/sw/bin/deploy-txn "$work/probe" || fail "unbrokered: probe does not look for deploy-txn"
grep -qF -- '[ -L /etc/deploy-txn/config.json ]' "$work/probe" || fail "unbrokered: probe does not check config symlink"
grep -qF BatchMode=yes "$work/probe_opts" || fail "unbrokered: probe missing BatchMode=yes"
grep -qF ServerAliveInterval=15 "$work/probe_opts" || fail "unbrokered: probe missing ServerAliveInterval=15"

reset
export STUB_DEPLOY_FAILURES=9
run minz-obs-0
expect_rc 1 "unbrokered failure"
[ "$(count '^deploy')" = 3 ] || fail "unbrokered failure: not three attempts"
[ "$(count 'deploy-txn')" = 0 ] || fail "unbrokered failure: used deploy-txn"

reset
export STUB_BIN="$bin"
run minz-obs-0
expect_rc 0 "brokered"
has "ssh sudo -n '$bin' begin --owner --commit $sha" || fail "brokered: begin without the pushed commit"
has "[--sudo] [sudo DEPLOY_TXN_ID=$id -u]" || fail "brokered: ID not passed to deploy"
has "ssh sudo -n '$bin' end $id" || fail "brokered: lock not released"
[ "$(line_of 'begin --owner')" -lt "$(line_of 'deploy [')" ] || fail "brokered: deployed before taking the lock"
[ "$(line_of 'deploy [')" -lt "$(line_of ' end ')" ] || fail "brokered: released before deploying"

reset
export STUB_BIN="$bin"
touch "$repo/dirty"
run minz-obs-0
rm "$repo/dirty"
expect_rc 0 "dirty tree"
has "ssh sudo -n '$bin' begin --owner" || fail "dirty tree: no lock"
[ "$(count '--commit')" = 0 ] || fail "dirty tree: passed a commit"

reset
export STUB_BIN="$bin"
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m two
run minz-obs-0
git -C "$repo" reset -q --hard "$sha"
expect_rc 0 "unpushed"
[ "$(count '--commit')" = 0 ] || fail "unpushed: passed a commit"

reset
export STUB_BIN="$bin" STUB_BEGIN_RC=75
run minz-obs-0
expect_rc 75 "busy"
[ "$(count 'begin --owner')" = 3 ] || fail "busy: not three tries"
[ "$(count '^deploy')" = 0 ] || fail "busy: deployed"
[ "$(count ' end ')" = 0 ] || fail "busy: released a lock it never took"
said "sudo deploy-txn show" || fail "busy: no way to see the holder"

reset
export STUB_BIN="$bin" STUB_BEGIN_RC="75 0"
run minz-obs-0
expect_rc 0 "busy then free"
[ "$(count 'begin --owner')" = 2 ] || fail "busy then free: wrong number of tries"
has "end $id" || fail "busy then free: not released"

reset
export STUB_BIN="$bin" STUB_BEGIN_RC=69
run minz-obs-0
expect_rc 69 "needs owner"
[ "$(count 'begin --owner')" = 1 ] || fail "needs owner: retried"
[ "$(count '^deploy')" = 0 ] || fail "needs owner: deployed"
said "sudo deploy-txn takeover" || fail "needs owner: no recovery steps"

reset
export STUB_BIN="$bin" STUB_BEGIN_RC=78
run minz-obs-0
expect_rc 78 "begin config error"
[ "$(count '^deploy')" = 0 ] || fail "begin config error: deployed"

reset
export STUB_BIN="$bin" STUB_ID='own_x;reboot'
run minz-obs-0
expect_rc 1 "bad ID"
[ "$(count '^deploy')" = 0 ] || fail "bad ID: deployed"

reset
export STUB_BIN='/tmp/deploy-txn'
run minz-obs-0
expect_rc 1 "bad path"
[ "$(count 'begin --owner')" = 0 ] || fail "bad path: ran it"

reset
export STUB_BIN='/nix/store/../bin/deploy-txn'
run minz-obs-0
expect_rc 1 "traversal path"
[ "$(count 'begin --owner')" = 0 ] || fail "traversal path: ran it"

reset
export STUB_BIN='/nix/store/abc123-deploy-txn?0.1.0/bin/deploy-txn'
run minz-obs-0
expect_rc 1 "question mark path"
[ "$(count 'begin --owner')" = 0 ] || fail "question mark path: ran it"

reset
export STUB_BIN='/nix/store/abc123-deploy..txn-0.1.0/bin/deploy-txn'
run minz-obs-0
expect_rc 1 "double dot path"
[ "$(count 'begin --owner')" = 0 ] || fail "double dot path: ran it"

reset
export STUB_PROBE_RC=3
run minz-obs-0
expect_rc 1 "config without binary"
[ "$(count '^deploy')" = 0 ] || fail "config without binary: deployed"

reset
export STUB_PROBE_RC=255
run minz-obs-0
expect_rc 1 "unreachable"
[ "$(count 'bash -s')" = 3 ] || fail "unreachable: not three probes"
[ "$(count '^deploy')" = 0 ] || fail "unreachable: deployed without knowing about the lock"

reset
export STUB_BIN="$bin" STUB_DEPLOY_FAILURES=1
run minz-obs-0
expect_rc 0 "second attempt"
[ "$(count 'begin --owner')" = 1 ] || fail "second attempt: lock taken twice"
[ "$(count 'DEPLOY_TXN_ID')" = 2 ] || fail "second attempt: ID missing on an attempt"
has "end $id" || fail "second attempt: not released as done"

reset
export STUB_BIN="$bin" STUB_DEPLOY_FAILURES=9
run minz-obs-0
expect_rc 1 "failed deploy"
[ "$(count ' end ')" = 1 ] || fail "failed deploy: not released exactly once"
has "end --failed $id" || fail "failed deploy: released as done"
said "releasing deploy lock $id" || fail "failed deploy: lock ID missing from wait message"
[ "$(line_of 'end --failed')" -gt "$(grep -nF 'pgrep' "$log" | tail -n1 | cut -d: -f1)" ] || fail "failed deploy: released before the activation check"

reset
export STUB_BIN="$bin" STUB_END_RC=77
run minz-obs-0
expect_rc 77 "release refused"
[ "$(count ' end ')" = 1 ] || fail "release refused: retried a refusal"
said "the deploy itself succeeded" || fail "release refused: looks like a failed deploy"
said "sudo deploy-txn end --failed $id" || fail "release refused: no way to release"

reset
export STUB_BIN="$bin" STUB_END_RC="255 0"
run minz-obs-0
expect_rc 0 "release after ssh drop"
[ "$(count ' end ')" = 2 ] || fail "release after ssh drop: not retried"

reset
export STUB_BIN="$bin" STUB_END_RC=77 STUB_DEPLOY_FAILURES=9
run minz-obs-0
expect_rc 1 "failed deploy and failed release"

reset
export STUB_BIN="$bin" STUB_SIGNAL=TERM
run minz-obs-0
expect_rc 143 "interrupted"
[ "$(count '^deploy')" = 1 ] || fail "interrupted: deployed again"
[ "$(count ' end ')" = 1 ] || fail "interrupted: not released exactly once"
has "end --failed $id" || fail "interrupted: released as done"

reset
export STUB_SIGNAL=TERM
run minz-obs-0
expect_rc 143 "interrupted unbrokered"
[ "$(count 'deploy-txn')" = 0 ] || fail "interrupted unbrokered: used deploy-txn"

echo "deploy-retry tests passed"
