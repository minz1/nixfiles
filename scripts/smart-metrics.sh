#!/usr/bin/env bash
set -euo pipefail

tmp="$(mktemp "$TEXTFILE_DIR/.smart.XXXXXX")"
trap 'rm -f "$tmp"' EXIT

read_device() {
    local path report rc=0
    path="$(readlink -f -- "$1")" || return 1
    report="$(timeout 45 smartctl --json=c -x "$path")" || rc=$?
    jq -ce --arg device "${path##*/}" '
        def numeric: select(type == "number");
        def wear:
            .model_family as $family
            | first(
                (.nvme_smart_health_information_log.percentage_used | numeric),
                (.ata_device_statistics.pages[]?.table[]?
                    | select(.name == "Percentage Used Endurance Indicator")
                    | .value | numeric),
                (.ata_smart_attributes.table[]?
                    | select(.name | IN("Media_Wearout_Indicator", "Percent_Lifetime_Remain",
                        "Wear_Leveling_Count", "SSD_Life_Left"))
                    | if .id == 230 and $family == "WD Blue / Red / Green SSDs"
                      then .raw.value | numeric | . % 65536 / 256 | floor
                      else .value | numeric | select(. <= 100) | 100 - .
                      end)
              ) // null;

        select(type == "object" and (.smart_status | type) == "object")
        | {
            device: $device,
            model: (.model_name // "unknown" | gsub("[^A-Za-z0-9._-]+"; "_")),
            healthy: (if .smart_status.passed == true then 1 else 0 end),
            temperature: (first(.temperature.current | numeric) // null),
            wear: wear
          }' <<< "$report" || return 1
    if (( rc & 7 )); then
        return 2
    fi
}

render() {
    jq -rs '
        def gauge($name; $field):
            "# TYPE \($name) gauge",
            (.[] | select(.[$field] != null)
                | "\($name){device=\"\(.device)\",model=\"\(.model)\"} \(.[$field])");
        gauge("smart_device_healthy"; "healthy"),
        gauge("smart_device_temperature_celsius"; "temperature"),
        gauge("smart_device_wear_percent"; "wear")'
}

read -ra devices <<< "$SMART_DEVICES"
success=1
[ "${#devices[@]}" -gt 0 ] || success=0
samples=""
for device in "${devices[@]}"; do
    rc=0
    sample="$(read_device "$device")" || rc=$?
    if [ -n "$sample" ]; then
        samples+="$sample"$'\n'
    fi
    if [ "$rc" -ne 0 ]; then
        echo "smart-metrics: incomplete or missing SMART report from $device (rc=$rc)" >&2
        success=0
    fi
done

render <<< "$samples" > "$tmp"
cat >> "$tmp" << METRICS
# TYPE smart_metrics_scrape_success gauge
smart_metrics_scrape_success $success
METRICS

chmod 0644 "$tmp"
mv "$tmp" "$TEXTFILE_DIR/smart.prom"
