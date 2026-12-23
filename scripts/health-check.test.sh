#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/health-check.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
export STUB_WORK="$work"
export PATH="$work/bin:$PATH"
unset HEALTH_RESTART_THRESHOLD

cat > "$work/bin/fleet" << 'EOF'
#!/usr/bin/env bash
case "$1" in
    hosts)
        [ "${STUB_HOSTS_RC:-0}" = 0 ] || exit "$STUB_HOSTS_RC"
        [ -z "${STUB_HOSTS_EMPTY:-}" ] || exit 0
        printf '%s\n' minz-a-0 minz-obs-0
        ;;
    target) echo "admin@$2" ;;
    *) exit 2 ;;
esac
EOF
cat > "$work/bin/ssh" << 'EOF'
#!/usr/bin/env bash
while [ "$1" = -o ]; do shift 2; done
export STUB_HOST="${1#*@}"
shift
echo "$STUB_HOST" >> "$STUB_WORK/ssh.log"
[ "$STUB_HOST" != "${STUB_UNREACHABLE:-}" ] || exit 255
exec "$@"
EOF
cat > "$work/bin/fleet-health" << 'EOF'
#!/usr/bin/env bash
cat > /dev/null
echo "OK   web (https://ok: HTTP 200)"
if [ "$STUB_HOST" = "${STUB_PROBE_FAILS:-}" ]; then
    echo "FAIL db (127.0.0.1:5432)"
    exit 1
fi
EOF
cat > "$work/bin/systemctl" << 'EOF'
#!/usr/bin/env bash
case "$1" in
    list-units)
        [ "${STUB_LIST_RC:-0}" = 0 ] || exit "$STUB_LIST_RC"
        printf '%s loaded active running x\n' calm.service loop.service
        ;;
    show)
        [ "${STUB_SHOW_RC:-0}" = 0 ] || exit "$STUB_SHOW_RC"
        if [ "$2" = loop.service ] && [ "$STUB_HOST" = minz-a-0 ]; then
            echo "${STUB_RESTARTS:-0}"
        else
            echo 0
        fi
        ;;
    *) exit 2 ;;
esac
EOF
cat > "$work/bin/curl" << 'EOF'
#!/usr/bin/env bash
echo "$STUB_HOST ${!#}" >> "$STUB_WORK/curl.log"
[ "${STUB_CURL_RC:-0}" = 0 ] || exit "$STUB_CURL_RC"
cat "$STUB_WORK/vm.json"
EOF
sed -i "1s|.*|#!$BASH|" "$work"/bin/*
chmod +x "$work"/bin/*

fail() {
    echo "FAIL: $1: $(cat "$work/out")" >&2
    exit 1
}
vm() { printf '%s' "$1" > "$work/vm.json"; }
run() {
    : > "$work/curl.log"
    : > "$work/ssh.log"
    bash "$script" > "$work/out" 2>&1
}
has() { grep -qxF -- "$1" "$work/out"; }
lacks() { ! grep -qF -- "$1" "$work/out"; }

up='{"status":"success","data":{"resultType":"vector","result":[{"metric":{"job":"a"},"value":[1766480000,"1"]},{"metric":{"job":"b"},"value":[1766480000.123,"1"]}]}}'
down='{"status":"success","data":{"resultType":"vector","result":[{"metric":{"job":"a"},"value":[1766480000, "0"]},{"metric":{"job":"b"},"value":[1766480000.123,"0"]},{"metric":{"job":"c"},"value":[1766480000,"1"]}]}}'

vm "$up"
run || fail "1: healthy fleet exits non-zero"
has "==> minz-a-0: OK" || fail "1: a-0 line"
has "==> minz-obs-0: OK" || fail "1: obs-0 line"
has "  all 2 scrape targets up" || fail "1: targets line"
has "All hosts healthy." || fail "1: summary"
grep -qxF 'minz-obs-0 http://127.0.0.1:9090/api/v1/query?query=up' "$work/curl.log" || fail "1: query not run on obs-0"

if STUB_PROBE_FAILS=minz-a-0 run; then fail "2: failing fleet-health ignored"; fi
has "==> minz-a-0: UNHEALTHY" || fail "2: a-0 line"
has "  FAIL db (127.0.0.1:5432)" || fail "2: failing probe not shown"
lacks "OK   web" || fail "2: passing probe shown"
has "==> minz-obs-0: OK" || fail "2: later host skipped"
has "Failed: minz-a-0" || fail "2: summary"

if STUB_RESTARTS=6 run; then fail "3: crash loop ignored"; fi
has "==> minz-a-0: UNHEALTHY" || fail "3: a-0 line"
has "  crash-looping: loop.service: 6 restarts" || fail "3: crash loop not shown"
lacks "calm.service" || fail "3: calm service reported"
STUB_RESTARTS=5 run || fail "3: restarts at the threshold reported"
if HEALTH_RESTART_THRESHOLD=2 STUB_RESTARTS=3 run; then fail "3: threshold override ignored"; fi
HEALTH_RESTART_THRESHOLD=10 STUB_RESTARTS=6 run || fail "3: raised threshold ignored"
if HEALTH_RESTART_THRESHOLD=abc run; then fail "3: non-numeric threshold accepted"; fi
if HEALTH_RESTART_THRESHOLD=99999999999999999999999 run; then fail "3: overflow threshold accepted"; fi
if STUB_SHOW_RC=1 run; then fail "3: systemctl show failure ignored"; fi
if STUB_RESTARTS=bad run; then fail "3: non-numeric restart count accepted"; fi

if STUB_LIST_RC=1 run; then fail "4: systemctl error ignored"; fi
has "  could not list services" || fail "4: message"

if STUB_UNREACHABLE=minz-a-0 run; then fail "5: unreachable host ignored"; fi
has "==> minz-a-0: unreachable" || fail "5: a-0 line"
has "Failed: minz-a-0" || fail "5: summary"

vm "$down"
if run; then fail "6: down targets ignored"; fi
has "  VictoriaMetrics has 2 of 3 scrape target(s) down" || fail "6: count"
has "Failed: vm-targets" || fail "6: summary"

vm "$up"
if STUB_CURL_RC=7 run; then fail "7: unreachable VictoriaMetrics ignored"; fi
has "  VictoriaMetrics query failed" || fail "7: message"
if STUB_UNREACHABLE=minz-obs-0 run; then fail "7: unreachable obs-0 ignored"; fi
has "Failed: minz-obs-0 vm-targets" || fail "7: summary"

for response in '' 'not-json' '{"status":"error","error":"x"}' \
    '{"status":"success","data":{"resultType":"vector","result":[]}}' \
    '{"status":"success","data":{"result":[{}]}}' \
    '{"status":"success","data":{"resultType":"vector","result":[{"metric":{}}]}}' \
    '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[null,"1"]}]}}' \
    "${up}"$'\n'"${down}" \
    '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1766480000,"NaN"]}]}}'; do
    vm "$response"
    if run; then fail "8: invalid or unexpected response accepted: $response"; fi
    has "  VictoriaMetrics returned invalid or empty target data" || has "  VictoriaMetrics has 1 of 1 scrape target(s) down" || fail "8: unexpected message for $response"
done

vm "$up"
if STUB_HOSTS_RC=1 run; then fail "9: fleet hosts error ignored"; fi
if STUB_HOSTS_EMPTY=1 run; then fail "9: empty fleet hosts accepted"; fi

echo "health-check.test.sh: all cases passed"
