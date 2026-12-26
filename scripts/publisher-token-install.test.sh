#!/usr/bin/env bash
set -euo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export STUB_WORK="$work"
mkdir -p "$work/bin" "$work/ram" "$work/repo/secrets"

cat > "$work/bin/git" << 'EOF'
echo "$STUB_WORK/repo"
EOF
cat > "$work/bin/find_ram_dir" << 'EOF'
echo "$STUB_WORK/ram"
EOF
cat > "$work/bin/id" << 'EOF'
[ -z "${STUB_NO_USER:-}" ]
EOF
cat > "$work/bin/sudo" << 'EOF'
echo "sudo $*" >> "$STUB_WORK/log"
if [[ $* == *attic-token ]]; then
    stat -c %a "${*: -2:1}" "$(dirname "${*: -2:1}")" > "$STUB_WORK/modes"
    cp "${*: -2:1}" "$STUB_WORK/installed"
fi
EOF
sed -i "1i #!$BASH" "$work"/bin/*
chmod +x "$work"/bin/*
export PATH="$work/bin:$PATH"

age-keygen -o "$work/key.txt" 2> /dev/null
export SOPS_AGE_KEY_FILE="$work/key.txt"
recipient=$(age-keygen -y "$work/key.txt")
sealed="$work/repo/secrets/closure-publisher.env"

fail() {
    echo "FAIL: $1" >&2
    cat "$work/said" >&2
    exit 1
}
part() { printf %s "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='; }
token() { echo "$(part '{"alg":"RS256"}').$(part "{\"sub\":\"publisher\",\"https://jwt.attic.rs/v1\":{\"caches\":$1}}").c2ln"; }
seal() {
    printf '%s=%s\n' "$1" "$2" > "$work/plain.env"
    sops encrypt --age "$recipient" "$work/plain.env" > "$sealed"
    secret=$2
}
run() {
    : > "$work/log"
    rm -f "$work/installed" "$work/modes"
    rc=0
    bash "$scripts/publisher-token-install.sh" "$@" > "$work/said" 2>&1 || rc=$?
    [ -z "${secret:-}" ] || ! grep -qF -- "$secret" "$work/said" "$work/log" || fail "the token was printed or passed as an argument"
    [ -z "$(ls -A "$work/ram")" ] || fail "a RAM directory was left behind"
}
refused() {
    local reason=$1
    run
    [ "$rc" -eq 1 ] || fail "exit $rc, want 1: $reason"
    grep -qF -- "$reason" "$work/said" || fail "want '$reason'"
    [ ! -s "$work/log" ] || fail "it installed something: $reason"
}

refused "there is no secrets/closure-publisher.env"
seal ATTIC_PUBLISHER_TOKEN "$(token '{"broker-deploy":{"r":1,"w":1}}')"
STUB_NO_USER=1 refused "turn on homelab.closurePublisher first"
run
[ "$rc" -eq 0 ] || fail "a good token was refused"
[ "$(cat "$work/installed")" = "$secret" ] || fail "another token was installed"
[ "$(cat "$work/modes")" = $'600\n700' ] || fail "the staged token has modes $(cat "$work/modes")"
grep -q '^sudo install -o closure-publisher -g closure-publisher -m 0400 .* /var/lib/closure-publisher/attic-token$' "$work/log" \
    || fail "the token was installed as $(cat "$work/log")"

seal ATTIC_PUBLISHER_TOKEN "$(token '{"broker-deploy":{"w":1},"homelab":{"w":1}}')"
refused "not an Attic token for the cache broker-deploy alone"
seal ATTIC_PUBLISHER_TOKEN "$(token '{"*":{"w":1}}')"
refused "not an Attic token for the cache broker-deploy alone"
seal ATTIC_PUBLISHER_TOKEN not-a-token-value
refused "not an Attic token for the cache broker-deploy alone"
seal ATTIC_PUSH_TOKEN "$(token '{"broker-deploy":{"w":1}}')"
refused "could not read ATTIC_PUBLISHER_TOKEN"

run extra
[ "$rc" -eq 2 ] || fail "it took an argument"

echo "publisher-token-install: all tests passed"
