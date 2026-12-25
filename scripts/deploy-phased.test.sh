#!/usr/bin/env bash
set -euo pipefail

scripts="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
unset SKIP_ATTIC_VERIFY SKIP_ATTIC_PUSH DEPLOY_UNPUSHED STUB_GIT_FETCH_RC STUB_GIT_UNPUSHED STUB_GIT_RC STUB_VERIFY_RC STUB_PUSH_RC STUB_RETRY_RC STUB_WAIT_RC STUB_NIX_BUILD_RC STUB_NIX_OMIT STUB_NIX_DUP STUB_CHECKS_RC STUB_SECRETS_RC STUB_ROLE_RC STUB_ALL_CONTROL_PLANE
export STUB_WORK="$work"
log="$work/log"
mkdir -p "$work/bin"
export PATH="$work/bin:$PATH"

cat > "$work/bin/verify-attic-closure" << 'EOF'
#!/usr/bin/env bash
echo "verify-attic-closure $*" >> "$STUB_WORK/log"
var="STUB_VERIFY_RC_${1//-/_}"
exit "${!var:-${STUB_VERIFY_RC:-0}}"
EOF
cat > "$work/bin/attic-push-local" << 'EOF'
#!/usr/bin/env bash
echo "attic-push-local $*" >> "$STUB_WORK/log"
host=${1#*-nixos-system-}
host=${host%-26.11}
var="STUB_PUSH_RC_${host//-/_}"
exit "${!var:-${STUB_PUSH_RC:-0}}"
EOF
cat > "$work/bin/deploy-retry" << 'EOF'
#!/usr/bin/env bash
echo "deploy-retry $*" >> "$STUB_WORK/log"
exit "${STUB_RETRY_RC:-0}"
EOF
cat > "$work/bin/deploy-wait-healthy" << 'EOF'
#!/usr/bin/env bash
echo "deploy-wait-healthy $*" >> "$STUB_WORK/log"
exit "${STUB_WAIT_RC:-0}"
EOF
cat > "$work/bin/fleet" << 'EOF'
#!/usr/bin/env bash
if [ "$*" = phases ]; then
    printf '%s\n' minz-vultr-nix-0 minz-home-nix-0 minz-attic-0 "minz-obs-0 minz-pki-0 minz-runner-0 minz-vultr-nix-1"
    exit 0
fi
if [ "$*" = "hosts --role control-plane" ]; then
    printf '%s\n' minz-attic-0 minz-home-nix-0 minz-pki-0
    [ -z "${STUB_ALL_CONTROL_PLANE:-}" ] || printf '%s\n' minz-vultr-nix-0 minz-obs-0 minz-runner-0 minz-vultr-nix-1
    exit "${STUB_ROLE_RC:-0}"
fi
if [ "$*" = "host attic" ]; then
    echo minz-attic-0
    exit 0
fi
echo "unexpected fleet call: $*" >&2
exit 99
EOF
cat > "$work/bin/check-secrets-encrypted" << 'EOF'
#!/usr/bin/env bash
echo "check-secrets-encrypted" >> "$STUB_WORK/log"
exit "${STUB_SECRETS_RC:-0}"
EOF
cat > "$work/bin/git" << 'EOF'
#!/usr/bin/env bash
[ "${STUB_GIT_RC:-0}" = 0 ] || exit "$STUB_GIT_RC"
case " $* " in
*" fetch "*) exit "${STUB_GIT_FETCH_RC:-0}" ;;
*" merge-base "*) exit "${STUB_GIT_UNPUSHED:-0}" ;;
esac
echo "$STUB_WORK"
EOF
cat > "$work/bin/nix" << 'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"#checks."* ]]; then
    echo "nix-checks $*" >> "$STUB_WORK/log"
    exit "${STUB_CHECKS_RC:-0}"
fi
echo "nix $*" >> "$STUB_WORK/log"
if [ "${1:-}" = build ]; then
    [ "${STUB_NIX_BUILD_RC:-0}" = 0 ] || exit "$STUB_NIX_BUILD_RC"
    hosts=()
    for a in "$@"; do
        if [[ "$a" =~ \#nixosConfigurations\.([^.]+)\. ]]; then
            hosts+=("${BASH_REMATCH[1]}")
        fi
    done
    for ((i = ${#hosts[@]} - 1; i >= 0; i--)); do
        [ "${hosts[$i]}" = "${STUB_NIX_OMIT:-}" ] && continue
        echo "/nix/store/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx-nixos-system-${hosts[$i]}-26.11"
        [ "${hosts[$i]}" = "${STUB_NIX_DUP:-}" ] && echo "/nix/store/yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy-nixos-system-${hosts[$i]}-26.11"
    done
fi
exit 0
EOF
sed -i "1s|.*|#!$BASH|" "$work"/bin/*
chmod +x "$work"/bin/*

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

path_of() {
    echo "/nix/store/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx-nixos-system-$1-26.11"
}

run() {
    : > "$log"
    bash "$scripts/deploy-phased.sh" "$@" > "$work/out" 2>&1
}

has() {
    grep -qxF -- "$1" "$log"
}

line_of() {
    grep -nxF -- "$1" "$log" | head -1 | cut -d: -f1
}

before() {
    local a b
    a=$(line_of "$1")
    b=$(line_of "$2")
    [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}

count() {
    grep -c -- "$1" "$log" || true
}

toplevel() {
    echo "${work}#nixosConfigurations.$1.config.system.build.toplevel"
}

run minz-obs-0 minz-attic-0 || fail "case 1: exited non-zero"
[ "$(count '^nix build')" = 1 ] || fail "case 1: expected exactly one nix build"
build_line=$(grep '^nix build' "$log")
[[ "$build_line" == *"$(toplevel minz-obs-0)"* ]] || fail "case 1: build lacks minz-obs-0"
[[ "$build_line" == *"$(toplevel minz-attic-0)"* ]] || fail "case 1: build lacks minz-attic-0"
[ "$(grep -o '#nixosConfigurations\.' <<< "$build_line" | wc -l)" = 2 ] || fail "case 1: build names other hosts"
[ "$(count 'flake check')" = 0 ] || fail "case 1: flake check still runs"
before "$build_line" "deploy-retry minz-attic-0" || fail "case 1: build not before first deploy"
has "verify-attic-closure minz-obs-0 $(path_of minz-obs-0)" || fail "case 1: obs-0 not verified with its path"
has "verify-attic-closure minz-attic-0 $(path_of minz-attic-0)" || fail "case 1: attic-0 not verified with its path"
[[ "$build_line" == *"--option substituters https://cache.nixos.org/ "* ]] || fail "case 1: build may substitute from Attic"
before "deploy-retry minz-attic-0" "deploy-retry minz-obs-0" || fail "case 1: phase order"
for h in minz-attic-0 minz-obs-0; do
    before "verify-attic-closure $h $(path_of "$h")" "attic-push-local $(path_of "$h")" || fail "case 1: $h pushed before it was verified"
    before "attic-push-local $(path_of "$h")" "deploy-retry $h" || fail "case 1: $h deployed before its push"
done
before "deploy-retry minz-attic-0" "attic-push-local $(path_of minz-obs-0)" || fail "case 1: obs-0 pushed before attic-0 was deployed"

run minz-obs-0 minz-vultr-nix-0 || fail "case 2: exited non-zero"
before "deploy-retry minz-vultr-nix-0" "deploy-retry minz-obs-0" || fail "case 2: phase order"

if STUB_NIX_BUILD_RC=1 run minz-obs-0 minz-runner-0; then fail "case 3: build failure not fatal"; fi
[ "$(count '^deploy-retry')" = 0 ] || fail "case 3: deployed after build failure"

for bad in minz-obs obs-0; do
    if run "$bad"; then fail "case 4: accepted '$bad'"; fi
    [ "$(count '^nix')" = 0 ] || fail "case 4: built for '$bad'"
done

if STUB_VERIFY_RC=1 run minz-obs-0 minz-vultr-nix-1; then fail "case 5: verify failure not fatal"; fi
[ "$(count '^deploy-retry')" = 0 ] || fail "case 5: deployed after verify failure"
[ "$(count '^attic-push-local')" = 0 ] || fail "case 5: pushed after verify failure"

run || fail "case 6: exited non-zero"
build_line=$(grep '^nix build' "$log")
[ "$(grep -o '#nixosConfigurations\.' <<< "$build_line" | wc -l)" = 4 ] || fail "case 6: build does not name exactly the 4 ordinary hosts"
for h in minz-vultr-nix-0 minz-obs-0 minz-runner-0 minz-vultr-nix-1; do
    has "verify-attic-closure $h $(path_of "$h")" || fail "case 6: $h not verified"
    has "deploy-retry $h" || fail "case 6: $h not deployed"
done
for h in minz-home-nix-0 minz-attic-0 minz-pki-0; do
    [ "$(count "$h")" = 0 ] || fail "case 6: control-plane host $h touched without being named"
done
[ "$(tail -1 "$work/out")" = "Skipped control-plane hosts (deploy each with 'just deploy node <host>'): minz-home-nix-0 minz-attic-0 minz-pki-0" ] || fail "case 6: skipped hosts not printed at the end"

STUB_VERIFY_RC_minz_vultr_nix_0=2 run minz-vultr-nix-0 || fail "case 7: unreachable Attic blocked an early-phase host"
has "deploy-retry minz-vultr-nix-0" || fail "case 7: vultr-nix-0 not deployed"

if STUB_VERIFY_RC_minz_obs_0=2 run minz-obs-0; then fail "case 8: unreachable Attic tolerated after attic phase"; fi
[ "$(count '^deploy-retry')" = 0 ] || fail "case 8: obs-0 deployed"

if STUB_VERIFY_RC_minz_vultr_nix_0=1 run minz-vultr-nix-0; then fail "case 9: mismatch tolerated on early-phase host"; fi
[ "$(count '^deploy-retry')" = 0 ] || fail "case 9: vultr-nix-0 deployed"

if STUB_NIX_OMIT=minz-runner-0 run minz-obs-0 minz-runner-0; then fail "case 10: missing path not fatal"; fi
[ "$(count '^deploy-retry')" = 0 ] || fail "case 10: deployed with a missing path"

SKIP_ATTIC_VERIFY=1 run || fail "case 11: exited non-zero"
[ "$(count '^verify-attic-closure')" = 0 ] || fail "case 11: verified despite SKIP_ATTIC_VERIFY"
[ "$(count '^attic-push-local')" = 0 ] || fail "case 11: pushed despite SKIP_ATTIC_VERIFY"
[ "$(count '^deploy-retry')" = 4 ] || fail "case 11: not all hosts deployed"

STUB_VERIFY_RC_minz_attic_0=2 run minz-attic-0 || fail "case 12: unreachable Attic blocked attic-0 itself"
has "deploy-retry minz-attic-0" || fail "case 12: attic-0 not deployed"

STUB_VERIFY_RC_minz_home_nix_0=2 run minz-home-nix-0 || fail "case 13: unreachable Attic blocked home-nix-0"
has "deploy-retry minz-home-nix-0" || fail "case 13: home-nix-0 not deployed"

if STUB_NIX_DUP=minz-obs-0 run minz-obs-0; then fail "case 14: ambiguous path not fatal"; fi
[ "$(count '^deploy-retry')" = 0 ] || fail "case 14: deployed with an ambiguous path"

run minz-obs-0 minz-obs-0 || fail "case 15: repeated host name rejected"
[ "$(count '^deploy-retry minz-obs-0$')" = 1 ] || fail "case 15: repeated host not deployed exactly once"

if STUB_GIT_RC=128 run minz-obs-0; then fail "case 16: git failure not fatal"; fi
[ "$(count '^nix')" = 0 ] || fail "case 16: built after git failure"

if STUB_GIT_UNPUSHED=1 run minz-obs-0; then fail "case 17: unpushed HEAD deployed"; fi
[ "$(count '^nix')" = 0 ] || fail "case 17: built with unpushed HEAD"
grep -q "origin/main" "$work/out" || fail "case 17: message does not name origin/main"
if grep -qi "attic" "$work/out"; then fail "case 17: message still refers to Attic"; fi

STUB_GIT_UNPUSHED=1 DEPLOY_UNPUSHED=1 run minz-obs-0 || fail "case 18: DEPLOY_UNPUSHED did not override"
has "deploy-retry minz-obs-0" || fail "case 18: obs-0 not deployed"

if STUB_GIT_FETCH_RC=1 run minz-obs-0; then fail "case 19: failed fetch tolerated"; fi
[ "$(count '^nix')" = 0 ] || fail "case 19: built after failed fetch"

SKIP_ATTIC_PUSH=1 run || fail "case 20: exited non-zero"
[ "$(count '^attic-push-local')" = 0 ] || fail "case 20: pushed despite SKIP_ATTIC_PUSH"
[ "$(count '^verify-attic-closure')" = 4 ] || fail "case 20: SKIP_ATTIC_PUSH skipped verification"
[ "$(count '^deploy-retry')" = 4 ] || fail "case 20: not all hosts deployed"

for h in minz-vultr-nix-0 minz-home-nix-0 minz-attic-0; do
    STUB_PUSH_RC=2 run "$h" || fail "case 21: unreachable Attic blocked $h"
    has "deploy-retry $h" || fail "case 21: $h not deployed"
done

if STUB_PUSH_RC=2 run minz-obs-0; then fail "case 22: unreachable Attic tolerated after attic phase"; fi
[ "$(count '^deploy-retry')" = 0 ] || fail "case 22: obs-0 deployed"
grep -q "minz-obs-0 (attic push failed)" "$work/out" || fail "case 22: failure not reported"

if STUB_PUSH_RC_minz_vultr_nix_0=1 run minz-vultr-nix-0 minz-obs-0; then fail "case 23: failed push tolerated on early-phase host"; fi
[ "$(count '^deploy-retry')" = 0 ] || fail "case 23: deployed after a failed push"

if STUB_PUSH_RC_minz_obs_0=1 run minz-obs-0 minz-runner-0; then fail "case 24: failed push not fatal"; fi
[ "$(count '^deploy-retry minz-obs-0$')" = 0 ] || fail "case 24: obs-0 deployed after its push failed"
has "deploy-retry minz-runner-0" || fail "case 24: runner-0 in the same phase not deployed"

run minz-pki-0 || fail "case 25: named control-plane host refused"
has "deploy-retry minz-pki-0" || fail "case 25: pki-0 not deployed"
[ "$(count '^deploy-retry')" = 1 ] || fail "case 25: deployed other hosts"
if grep -q "Skipped" "$work/out"; then fail "case 25: reported skipped hosts for a named deploy"; fi

run minz-pki-0 minz-obs-0 minz-home-nix-0 || fail "case 26: control-plane and ordinary mix refused"
[ "$(count '^deploy-retry')" = 3 ] || fail "case 26: not exactly the named hosts deployed"
before "deploy-retry minz-home-nix-0" "deploy-retry minz-obs-0" || fail "case 26: phase order"
before "deploy-retry minz-home-nix-0" "deploy-retry minz-pki-0" || fail "case 26: phase order"

if run minz-pki-0 minz-nope-0; then fail "case 27: unknown host accepted next to a known one"; fi
grep -qxF "Unknown host: minz-nope-0" "$work/out" || fail "case 27: unknown host not named"
[ "$(count '^nix')" = 0 ] || fail "case 27: built for an unknown host"

for h in minz-obs-0 minz-pki-0; do
    if STUB_CHECKS_RC=1 SKIP_ATTIC_VERIFY=1 SKIP_ATTIC_PUSH=1 DEPLOY_UNPUSHED=1 run "$h"; then fail "case 28: failing checks not fatal for $h"; fi
    [ "$(count '^nix build')" = 0 ] || fail "case 28: built $h after failing checks"
    [ "$(count '^deploy-retry')" = 0 ] || fail "case 28: deployed $h after failing checks"
done

if STUB_SECRETS_RC=1 run minz-obs-0; then fail "case 29: plaintext secret not fatal"; fi
[ "$(count '^nix')" = 0 ] || fail "case 29: built after a failed secrets check"

run minz-obs-0 || fail "case 30: exited non-zero"
checks_line=$(grep '^nix-checks' "$log")
for c in sops-policy sops-policy-test wg-sources-assertions internal-proxy-assertions fleet-output fleet-negative minz-broker minz-broker-lint minz-broker-race broker-agent-ca broker-ceiling broker-firewall-assertions; do
    [[ "$checks_line " == *" ${work}#checks.x86_64-linux.$c "* ]] || fail "case 30: $c not built"
done
[[ "$checks_line" == *"--option substituters https://cache.nixos.org/ "* ]] || fail "case 30: checks may be substituted from Attic"
before "check-secrets-encrypted" "$checks_line" || fail "case 30: secrets check did not run"
before "$checks_line" "$(grep '^nix build' "$log")" || fail "case 30: checks not before the host build"
for lab_check in broker-fail-closed broker-lab-isolation; do
    [[ "$checks_line " == *" ${work}#checks.x86_64-linux.$lab_check "* ]] || fail "case 30: $lab_check not built"
done

if STUB_ROLE_RC=1 run; then fail "case 31: unknown control-plane set not fatal"; fi
[ "$(count '^nix')" = 0 ] || fail "case 31: built without knowing the control-plane hosts"

if STUB_RETRY_RC=1 run; then fail "case 32: failed deploy not fatal"; fi
grep -q "^Skipped control-plane hosts" "$work/out" || fail "case 32: skipped hosts not printed after a failure"

if STUB_ALL_CONTROL_PLANE=1 run; then fail "case 33: empty selection reported as a deploy"; fi
[ "$(count '^nix-checks')" = 1 ] || fail "case 33: checks skipped for an empty selection"
[ "$(count '^nix build')" = 0 ] || fail "case 33: nix build called without a host"
grep -q "^No hosts selected" "$work/out" || fail "case 33: empty selection not reported"
grep -q "^Skipped control-plane hosts.* minz-vultr-nix-0 .*minz-pki-0" "$work/out" || fail "case 33: skipped hosts not printed"

echo "deploy-phased.test.sh: all cases passed"
