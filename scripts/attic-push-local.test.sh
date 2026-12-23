#!/usr/bin/env bash
set -euo pipefail

scripts="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export STUB_WORK="$work" ATTIC_PUSH_RETRY_DELAY=0
unset XDG_CONFIG_HOME
mkdir -p "$work/bin" "$work/ram" "$work/repo/secrets/shared"
export PATH="$work/bin:$PATH"

cat > "$work/bin/fleet" << 'EOF'
#!/usr/bin/env bash
case "$*" in
    "host attic") echo minz-attic-0 ;;
    "address minz-attic-0") echo 10.10.0.12 ;;
    *) exit 99 ;;
esac
EOF
cat > "$work/bin/git" << 'EOF'
#!/usr/bin/env bash
echo "$STUB_WORK/repo"
EOF
cat > "$work/bin/curl" << 'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$STUB_WORK/log"
exit "${STUB_CURL_RC:-0}"
EOF
cat > "$work/bin/find_ram_dir" << 'EOF'
#!/usr/bin/env bash
echo "$STUB_WORK/ram"
EOF
cat > "$work/bin/nix" << 'EOF'
#!/usr/bin/env bash
echo "nix $*" >> "$STUB_WORK/log"
[ "${STUB_NIX_RC:-0}" = 0 ] || exit "$STUB_NIX_RC"
if [ -n "${STUB_HOMELAB_PATH:-}" ]; then
    jq -nc --arg p "$STUB_HOMELAB_PATH" '{($p): {signatures: ["homelab:abc123"]}, "/nix/store/a": {signatures: ["cache.nixos.org-1:xyz"]}}'
else
    jq -nc '{"/nix/store/a": {signatures: ["cache.nixos.org-1:xyz"]}, "/nix/store/b": {signatures: []}}'
fi
EOF
cat > "$work/bin/attic" << 'EOF'
#!/usr/bin/env bash
echo "attic $*" >> "$STUB_WORK/log"
cp "$XDG_CONFIG_HOME/attic/config.toml" "$STUB_WORK/seen.toml"
cp "$(sed -n 's/^token-file = "\(.*\)"$/\1/p' "$XDG_CONFIG_HOME/attic/config.toml")" "$STUB_WORK/seen.token"
stat -c %a "$XDG_CONFIG_HOME" "$XDG_CONFIG_HOME/attic" "$XDG_CONFIG_HOME/attic/token" "$XDG_CONFIG_HOME/attic/config.toml" > "$STUB_WORK/seen.modes"
n=$(grep -c '^attic ' "$STUB_WORK/log")
[ "$n" -gt "${STUB_ATTIC_FAILS:-0}" ]
EOF
sed -i "1s|.*|#!$BASH|" "$work"/bin/*
chmod +x "$work"/bin/*

age-keygen -o "$work/key.txt" 2> /dev/null
export SOPS_AGE_KEY_FILE="$work/key.txt"
recipient=$(age-keygen -y "$work/key.txt")
cat > "$work/.sops.yaml" << CONF
creation_rules:
  - age: $recipient
CONF
seal() { (cd "$work" && sops encrypt --filename-override "$1" "$2" > "$work/repo/secrets/$1"); }
echo 'attic_push_token: shared-token-value' > "$work/plain.yaml"
echo 'ATTIC_PUSH_TOKEN=desktop-token-value' > "$work/plain.env"
seal shared/forgejo.yaml "$work/plain.yaml"

fail() {
    echo "FAIL: $1" >&2
    cat "$work/out" >&2
    exit 1
}
run() {
    : > "$work/log"
    rm -f "$work"/seen.*
    rc=0
    bash "$scripts/attic-push-local.sh" "$@" > "$work/out" 2>&1 || rc=$?
    ! grep -q 'token-value' "$work/out" "$work/log" || fail "token printed or passed as an argument"
    [ -z "$(ls -A "$work/ram")" ] || fail "RAM directory left behind"
}

run /nix/store/a /nix/store/b
[ "$rc" = 0 ] || fail "1: exit $rc"
grep -qxF 'curl -fsS --max-time 5 https://10.10.0.12/homelab/nix-cache-info' "$work/log" || fail "1: probe"
grep -qxF 'attic push homelab --ignore-upstream-cache-filter /nix/store/a /nix/store/b' "$work/log" || fail "1: push arguments"
[ "$(cat "$work/seen.token")" = shared-token-value ] || fail "1: fallback token"
grep -qxF 'endpoint = "https://minz-attic-0.internal/"' "$work/seen.toml" || fail "1: endpoint"
[ "$(cat "$work/seen.modes")" = $'700\n700\n600\n600' ] || fail "1: modes $(cat "$work/seen.modes")"

seal attic-push.env "$work/plain.env"
run /nix/store/a
[ "$rc" = 0 ] || fail "2: exit $rc"
[ "$(cat "$work/seen.token")" = desktop-token-value ] || fail "2: desktop token not preferred"

STUB_ATTIC_FAILS=2 run /nix/store/a
[ "$rc" = 0 ] || fail "3: third attempt not made, exit $rc"
[ "$(grep -c '^attic ' "$work/log")" = 3 ] || fail "3: attempts"

STUB_ATTIC_FAILS=9 run /nix/store/a
[ "$rc" = 1 ] || fail "4: persistent failure exit $rc"
[ "$(grep -c '^attic ' "$work/log")" = 3 ] || fail "4: attempts"

STUB_CURL_RC=7 run /nix/store/a
[ "$rc" = 2 ] || fail "5: unreachable exit $rc"
[ "$(grep -c '^attic ' "$work/log" || true)" = 0 ] || fail "5: pushed to an unreachable cache"

echo 'other: x' > "$work/plain.yaml"
rm "$work/repo/secrets/attic-push.env"
seal shared/forgejo.yaml "$work/plain.yaml"
run /nix/store/a
[ "$rc" = 1 ] || fail "6: missing token exit $rc"

SOPS_AGE_KEY_FILE=/nonexistent run /nix/store/a
[ "$rc" = 1 ] || fail "7: undecryptable token exit $rc"

run
[ "$rc" = 64 ] || fail "8: no arguments exit $rc"

STUB_HOMELAB_PATH=/nix/store/zzz-poisoned run /nix/store/a
[ "$rc" = 1 ] || fail "9: homelab-signed path exit $rc"
grep -qF '/nix/store/zzz-poisoned' "$work/out" || fail "9: offending path not reported"
[ "$(grep -c '^attic ' "$work/log" || true)" = 0 ] || fail "9: pushed closure with homelab-signed path"

STUB_NIX_RC=1 run /nix/store/a
[ "$rc" -ne 0 ] || fail "10: nix path-info failure exit $rc"
[ "$(grep -c '^attic ' "$work/log" || true)" = 0 ] || fail "10: pushed after nix path-info failure"

echo "attic-push-local.test.sh: all cases passed"
