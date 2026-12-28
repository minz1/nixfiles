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

cat > "$work/bin/fleet" << 'EOF'
#!/usr/bin/env bash
case "$1" in
    target) echo "minz1@$2.test" ;;
    *) exit 99 ;;
esac
EOF
cat > "$work/bin/ssh" << 'EOF'
#!/usr/bin/env bash
while [ "$1" = -o ]; do shift 2; done
shift
echo "ssh $*" >> "$STUB_WORK/log"
case "$*" in
    "pgrep -x activate") exit 1 ;;
esac
exit 99
EOF
cat > "$work/bin/deploy" << 'EOF'
#!/usr/bin/env bash
printf 'deploy' >> "$STUB_WORK/log"
printf ' [%s]' "$@" >> "$STUB_WORK/log"
printf '\n' >> "$STUB_WORK/log"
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

fail() {
    echo "FAIL: $1" >&2
    cat "$log" "$work/err" >&2
    exit 1
}
reset() {
    rm -f "$log" "$work/err" "$work/deploys"
    : > "$log"
    unset STUB_DEPLOY_FAILURES
}
run() {
    rc=0
    { (cd "$repo" && bash "$scripts/deploy-retry.sh" "$@") > /dev/null 2> "$work/err" || rc=$?; } 2> /dev/null
}
count() { grep -c -- "$1" "$log" || true; }
expect_rc() { [ "$rc" -eq "$1" ] || fail "$2: exit $rc, want $1"; }

plain_deploy() { printf 'deploy [--skip-checks] [%s#%s]' "$(git -C "$repo" rev-parse --show-toplevel)" "$1"; }

reset
run minz-obs-0
expect_rc 0 "single attempt"
[ "$(cat "$log")" = "$(plain_deploy minz-obs-0)" ] || fail "single attempt: unexpected log"

reset
export STUB_DEPLOY_FAILURES=1
run minz-obs-0
expect_rc 0 "retry succeeds"
[ "$(count '^deploy')" = 2 ] || fail "retry succeeds: expected 2 attempts"
[ "$(count '^ssh pgrep -x activate$')" = 1 ] || fail "retry succeeds: expected idle wait"

reset
export STUB_DEPLOY_FAILURES=9
run minz-obs-0
expect_rc 1 "exhausted retries"
[ "$(count '^deploy')" = 3 ] || fail "exhausted retries: expected 3 attempts"

echo "deploy-retry tests passed"
