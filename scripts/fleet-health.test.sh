#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/fleet-health.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/textfile"
export STUB_WORK="$work" HEALTH_PROBES="$work/probes.json"
export PATH="$work/bin:$PATH"

cat > "$work/bin/curl" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_WORK/curl.log"
case "${!#}" in
    *down*) exit 7 ;;
    *teapot*) printf 418 ;;
    *) printf 200 ;;
esac
EOF
cat > "$work/bin/systemctl" << 'EOF'
#!/usr/bin/env bash
[ "${STUB_SYSTEMCTL_RC:-0}" = 0 ] || exit "$STUB_SYSTEMCTL_RC"
printf '%s' "${STUB_FAILED_UNITS:-}"
EOF
cat > "$work/bin/timeout" << 'EOF'
#!/usr/bin/env bash
echo "$1 ${!#}" >> "$STUB_WORK/tcp.log"
[ "${!#}" = "exec 3<> /dev/tcp/127.0.0.1/9000" ]
EOF
sed -i "1s|.*|#!$BASH|" "$work"/bin/*
chmod +x "$work"/bin/*

fail() {
    echo "FAIL: $1: $(cat "$work/out")" >&2
    exit 1
}
probes() {
    jq -n "$1 | map_values({url: null, tcpPort: null, expectStatus: [200], caFile: null, timeoutSec: 5} + .)" > "$HEALTH_PROBES"
}
run() {
    : > "$work/curl.log"
    : > "$work/tcp.log"
    bash "$script" "$@" > "$work/out" 2>&1
}
has() { grep -qxF -- "$1" "$2"; }

probes '{web: {url: "https://ok", caFile: "/ca.crt", timeoutSec: 3}, tea: {url: "http://teapot", expectStatus: [200, 418]}, sock: {tcpPort: 9000}}'
run || fail "1: healthy host exits non-zero"
has "OK   web (https://ok: HTTP 200)" "$work/out" || fail "1: web line"
has "OK   tea (http://teapot: HTTP 418)" "$work/out" || fail "1: tea line"
has "OK   sock (127.0.0.1:9000)" "$work/out" || fail "1: sock line"
has "OK   systemd units" "$work/out" || fail "1: units line"
grep -q -- '--max-time 3 --cacert /ca.crt https://ok$' "$work/curl.log" || fail "1: CA file or timeout not passed"
grep -q -- '--max-time 5 http://teapot$' "$work/curl.log" || fail "1: CA file passed to a probe without one"
has "5 exec 3<> /dev/tcp/127.0.0.1/9000" "$work/tcp.log" || fail "1: TCP timeout not passed"

probes '{down: {url: "http://down"}, tea: {url: "http://teapot"}, sock: {tcpPort: 9001}, web: {url: "http://ok"}}'
if run; then fail "2: failing probes exit zero"; fi
has "FAIL down (http://down: curl exit 7)" "$work/out" || fail "2: down line"
has "FAIL tea (http://teapot: HTTP 418)" "$work/out" || fail "2: unexpected status accepted"
has "FAIL sock (127.0.0.1:9001)" "$work/out" || fail "2: closed port accepted"
has "OK   web (http://ok: HTTP 200)" "$work/out" || fail "2: later probe skipped"

run --textfile "$work/textfile/fleet-health.prom" || fail "3: textfile mode fails on a failing probe"
prom="$work/textfile/fleet-health.prom"
for line in 'homelab_health_probe_ok{probe="down"} 0' 'homelab_health_probe_ok{probe="tea"} 0' \
    'homelab_health_probe_ok{probe="sock"} 0' 'homelab_health_probe_ok{probe="web"} 1'; do
    has "$line" "$prom" || fail "3: missing $line"
done
grep -qE '^homelab_health_check_timestamp_seconds [0-9]+$' "$prom" || fail "3: timestamp"
[ "$(stat -c %a "$prom")" = 644 ] || fail "3: mode $(stat -c %a "$prom")"
[ "$(find "$work/textfile" -type f | wc -l)" = 1 ] || fail "3: temp file left behind"
[ "$(grep -c '^OK' "$work/out")" = 0 ] || fail "3: textfile mode logs passing probes"

if run --textfile "$work/missing/fleet-health.prom"; then fail "4: unwritable directory ignored"; fi

probes '{}'
run || fail "5: host without probes exits non-zero"
has "OK   systemd units" "$work/out" || fail "5: units line"

if STUB_FAILED_UNITS=$'a.service loaded failed failed A\nb.timer loaded failed failed B\n' run; then fail "6: failed units ignored"; fi
has "FAIL unit a.service" "$work/out" || fail "6: a.service"
has "FAIL unit b.timer" "$work/out" || fail "6: b.timer"

if STUB_SYSTEMCTL_RC=1 run; then fail "7: systemctl error ignored"; fi

rc=0
run --nope || rc=$?
[ "$rc" = 2 ] || fail "8: bad argument exit $rc"

echo "fleet-health.test.sh: all cases passed"
