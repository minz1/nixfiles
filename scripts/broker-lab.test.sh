#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/broker-lab.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
part=0-smoke
lab=lab

fail() {
    echo "FAIL: $1" >&2
    cat "$tmp/out" >&2
    exit 1
}

mkdir -p "$tmp/bin" "$tmp/repo" "$tmp/scratch"
cat > "$tmp/bin/nix" << EOF
#!$BASH
echo "nix \$*" >> "$tmp/log"
case "\$*" in
    "eval --json "*) echo '{"0":["0-smoke"],"2":["2-app","2-net"],"3":["2-net"]}' ;;
    "eval --raw "*) echo "/nix/store/\${*##*parts.}" ;;
    "path-info "*) [ "\${STUB_RESULTS:-0}" = 1 ] ;;
    "build "*) [ "\${STUB_BUILD_RC:-0}" = 0 ] ;;
    "run "*) [ "\${STUB_RUN_RC:-0}" = 0 ] && mkdir "\${@: -1}" && echo new > "\${@: -1}/identities.json" ;;
    *) exit 9 ;;
esac
EOF
cat > "$tmp/bin/df" << EOF
#!$BASH
printf 'Avail\n%s\n' "\${STUB_DISK:-100}"
EOF
cat > "$tmp/bin/pgrep" << EOF
#!$BASH
exit "\${STUB_PGREP_RC:-1}"
EOF
chmod +x "$tmp"/bin/*
export PATH="$tmp/bin:$PATH"
printf 'MemTotal: 16777216 kB\nMemAvailable: 8388608 kB\n' > "$tmp/meminfo"
printf 'MemTotal: 16777216 kB\nMemAvailable: 4194304 kB\n' > "$tmp/meminfo-low"
export LAB_MEMINFO="$tmp/meminfo" LAB_MARKS="$tmp/marks"
printf 'lab-public-key+/=\nSHA256:labfingerprint\n' > "$LAB_MARKS"

cd "$tmp/repo"
git init -q
mkdir -p "$lab" docs hosts just scripts
echo "lab-public-key+/=" > "${lab}/identities.json"
echo "import ./$lab { }" > flake.nix
echo "${lab}/" > just/lab.just
echo "${lab}/" > scripts/broker-lab.sh
echo "the design names ${lab}/topology.nix" > docs/design.md
echo "gitlab/ homelab/x labels/ just/lab.just broker-lab-isolation" > hosts/a.nix

run() {
    : > "$tmp/log"
    local rc=0
    TMPDIR="$tmp/scratch" bash "$script" "$@" > "$tmp/out" 2>&1 || rc=$?
    [ -z "$(ls -A "$tmp/scratch")" ] || fail "'$*' left files behind"
    return "$rc"
}
builds() { grep -c '^nix build' "$tmp/log" || true; }

run scan || fail "clean tree refused"
[ ! -s "$tmp/log" ] || fail "scan called nix"

plant() {
    local file=$1 text=$2 shown=$3
    mkdir -p "$(dirname "$file")"
    printf '%s\n' "$text" > "$file"
    if run scan; then fail "planted $file accepted"; fi
    grep -qF -- "$shown" "$tmp/out" || fail "planted $file not named"
    if run run "$part"; then fail "ran a part with planted $file"; fi
    [ "$(builds)" = 0 ] || fail "built a part with planted $file"
    rm "$file"
    run scan || fail "still refused after removing $file"
}
plant hosts/key.nix 'key = "ssh-ed25519 lab-public-key+/=";' "./hosts/key.nix:1:lab-public-key+/="
plant docs/notes.md 'SHA256:labfingerprint' "./docs/notes.md:1:SHA256:labfingerprint"
plant "hosts/${lab}/key.nix" 'SHA256:labfingerprint' "./hosts/${lab}/key.nix:1:"
plant "hosts/odd name.nix" 'SHA256:labfingerprint' "./hosts/odd name.nix:1:"
plant hosts/import.nix "imports = [ ../${lab}/tap.nix ];" "./hosts/import.nix:1:"
plant hosts/directory.nix "imports = [ ../$lab ];" "./hosts/directory.nix:1:"
plant scripts/other.sh "cat ${lab}/identities.json" "./scripts/other.sh:1:"

mkdir -p other/checkout
echo gitdir > other/checkout/.git
echo "lab-public-key+/=" > other/checkout/key
run scan || fail "searched another checkout"
rm -r other

chmod 000 hosts/a.nix
if [ ! -r hosts/a.nix ] && run scan; then fail "an unreadable file was skipped silently"; fi
chmod 644 hosts/a.nix
: > "$tmp/empty"
if LAB_MARKS="$tmp/empty" run scan; then fail "scanned without a list of keys"; fi
mkdir "$tmp/nothing"
if run scan "$tmp/nothing"; then fail "an empty directory passed"; fi

run run "$part" || fail "run failed"
grep -qF "brokerLab.parts.\"$part\"" "$tmp/log" || fail "part not built"
if STUB_BUILD_RC=1 run run "$part"; then fail "a failed part passed"; fi
if STUB_DISK=24 run run "$part"; then fail "ran with too little disk"; fi
[ "$(builds)" = 0 ] || fail "built with too little disk"
if LAB_MEMINFO="$tmp/meminfo-low" run run "$part"; then fail "ran with too little memory"; fi
[ "$(builds)" = 0 ] || fail "built with too little memory"
STUB_PGREP_RC=0 run run "$part" || fail "a running build isn't fatal"
grep -q "timings will be off" "$tmp/out" || fail "no warning about a running build"
if run run 'x"; evil'; then fail "bad part name accepted"; fi
[ "$(builds)" = 0 ] || fail "built a bad part name"

run phase 2 || fail "phase 2 failed"
[ "$(builds)" = 2 ] || fail "phase 2 didn't run both parts"
if STUB_BUILD_RC=1 run phase 2; then fail "a phase with a failed part passed"; fi
[ "$(builds)" = 1 ] || fail "went on after a failed part"
if run phase 9; then fail "a phase without parts passed"; fi
[ "$(builds)" = 0 ] || fail "built for a phase without parts"
run all || fail "all failed"
[ "$(builds)" = 3 ] || fail "all didn't run each part once"

if run verify 2; then fail "verified without results"; fi
if run verify 9; then fail "verified a phase without parts"; fi
STUB_RESULTS=1 run verify 2 || fail "didn't accept results"
[ "$(builds)" = 0 ] || fail "verify built something"

if STUB_RUN_RC=1 run fixtures; then fail "fixtures passed without labctl"; fi
run fixtures || fail "fixtures failed"
grep -qx new "${lab}/identities.json" || fail "identities not written"

for bad in "" "run" "scan a b" "all 2" "nonsense"; do
    read -ra words <<< "$bad"
    rc=0
    run ${words[@]+"${words[@]}"} || rc=$?
    [ "$rc" = 2 ] || fail "usage: '$bad' gave $rc"
done
echo "broker-lab tests passed"
