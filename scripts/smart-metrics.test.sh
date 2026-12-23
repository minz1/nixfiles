#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/out" "$work/dev" "$work/reports"

echo "#!$BASH" > "$work/bin/smartctl"
cat >> "$work/bin/smartctl" << 'STUB'
[ "$1" = --json=c ] && [ "$2" = -x ] || exit 1
name="${3##*/}"
[ ! -f "$REPORTS/$name" ] || cat "$REPORTS/$name"
[ ! -f "$REPORTS/$name.status" ] || exit "$(cat "$REPORTS/$name.status")"
STUB
chmod +x "$work/bin/smartctl"

touch "$work/dev/nvme0n1" "$work/dev/sda"
ln -s nvme0n1 "$work/dev/by-id-nvme"
ln -s sda "$work/dev/by-id-sata"

export PATH="$work/bin:$PATH" REPORTS="$work/reports" TEXTFILE_DIR="$work/out"
export SMART_DEVICES="$work/dev/by-id-nvme $work/dev/by-id-sata"
prom="$work/out/smart.prom"
nvme='device="nvme0n1",model="SAMSUNG_MZALQ256HAJD-000L1"'
sata='device="sda",model="WDC_WDBNCE5000PNC"'

fail() {
    echo "FAIL: $1" >&2
    cat "$prom" >&2
    exit 1
}
has() { grep -qxF -- "$1" "$prom" || fail "missing: $1"; }
lacks() { ! grep -qF -- "$1" "$prom" || fail "unexpected: $1"; }
run() { bash "$here/smart-metrics.sh" 2> "$work/err"; }

reset() {
    rm -f "$REPORTS"/*
    cat > "$REPORTS/nvme0n1" << 'JSON'
{"model_name":"SAMSUNG MZALQ256HAJD-000L1","smart_status":{"passed":true},"temperature":{"current":41},"nvme_smart_health_information_log":{"percentage_used":7}}
JSON
    cat > "$REPORTS/sda" << 'JSON'
{"model_name":"WDC  WDBNCE5000PNC","smart_status":{"passed":true},"temperature":{"current":35},"ata_device_statistics":{"pages":[{"number":7,"table":[{"offset":8,"name":"Percentage Used Endurance Indicator","value":11}]}]},"ata_smart_attributes":{"table":[{"id":9,"name":"Power_On_Hours","value":100,"raw":{"value":9000}},{"id":230,"name":"Unknown_SSD_Attribute","value":13,"raw":{"value":14688974671196}},{"id":233,"name":"Media_Wearout_Indicator","value":100,"raw":{"value":57669}}]}}
JSON
}

reset
run
has "smart_device_healthy{$nvme} 1"
has "smart_device_healthy{$sata} 1"
has "smart_device_temperature_celsius{$nvme} 41"
has "smart_device_temperature_celsius{$sata} 35"
has "smart_device_wear_percent{$nvme} 7"
has "smart_device_wear_percent{$sata} 11"
has 'smart_metrics_scrape_success 1'
[ "$(stat -c %a "$prom")" = 644 ] || fail "mode is not 0644"
[ "$(grep -c '^# TYPE' "$prom")" = 4 ] || fail "TYPE lines repeated"

cat > "$REPORTS/sda" << 'JSON'
{"model_family":"WD Blue / Red / Green SSDs","model_name":"WDC  WDBNCE5000PNC","smart_status":{"passed":true},"temperature":{"current":35},"ata_smart_attributes":{"table":[{"id":230,"name":"Media_Wearout_Indicator","value":6,"raw":{"value":6695923090967}}]}}
JSON
run
has "smart_device_wear_percent{$sata} 6"

for name in Media_Wearout_Indicator Percent_Lifetime_Remain Wear_Leveling_Count SSD_Life_Left; do
    jq -c --arg name "$name" '.model_family = "Other SSDs"
        | del(.ata_device_statistics)
        | .ata_smart_attributes.table = [{id: 233, name: $name, value: 88, raw: {value: 5}}]' \
        "$REPORTS/sda" > "$work/other"
    mv "$work/other" "$REPORTS/sda"
    run
    has "smart_device_wear_percent{$sata} 12"
done
jq -c '.ata_smart_attributes.table[0].value = 200' "$REPORTS/sda" > "$work/other"
mv "$work/other" "$REPORTS/sda"
run
lacks "smart_device_wear_percent{$sata}"
has 'smart_metrics_scrape_success 1'

reset
sed -i 's/"passed":true/"passed":false/' "$REPORTS/sda"
echo 24 > "$REPORTS/sda.status"
run
has "smart_device_healthy{$sata} 0"
has "smart_device_healthy{$nvme} 1"
has 'smart_metrics_scrape_success 1'

reset
echo '{"model_name":"WDC  WDBNCE5000PNC","smart_status":{"passed":true}}' > "$REPORTS/sda"
echo 4 > "$REPORTS/sda.status"
run
has "smart_device_healthy{$sata} 1"
lacks "smart_device_wear_percent{$sata}"
has "smart_device_healthy{$nvme} 1"
has 'smart_metrics_scrape_success 0'
grep -q 'by-id-sata' "$work/err" || fail "partial failure device not reported"

reset
echo '{"model_name":"Bare","smart_status":{"passed":true},"temperature":{"current":null}}' > "$REPORTS/sda"
run
has 'smart_device_healthy{device="sda",model="Bare"} 1'
lacks 'smart_device_temperature_celsius{device="sda"'
lacks 'smart_device_wear_percent{device="sda"'
has 'smart_metrics_scrape_success 1'

for body in '' 'not json' null '[]' '{"smartctl":{"exit_status":2}}'; do
    reset
    printf '%s' "$body" > "$REPORTS/sda"
    echo 2 > "$REPORTS/sda.status"
    run
    has "smart_device_healthy{$nvme} 1"
    lacks 'device="sda"'
    has 'smart_metrics_scrape_success 0'
    grep -q 'by-id-sata' "$work/err" || fail "failed device not reported"
done

reset
SMART_DEVICES="" run
has 'smart_metrics_scrape_success 0'

[ "$(find "$work/out" -type f | wc -l)" = 1 ] || fail "temporary files left behind"
echo "smart-metrics: ok"
