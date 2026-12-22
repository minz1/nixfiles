#!/usr/bin/env bash
set -euo pipefail

tmp="$(mktemp "$TEXTFILE_DIR/.decypharr.XXXXXX")"
trap 'rm -f "$tmp"' EXIT

fetch() {
    curl -K "$CURL_CONFIG" -fsS --connect-timeout 5 --max-time 20 "$DECYPHARR_URL$1"
}

repair_status() {
    fetch /api/repair/status | jq -ce '
        select(type == "object" and (.enabled | type) == "boolean" and (.health_counts | type) == "object")'
}

debug_stats() {
    fetch /debug/stats | jq -ce '
        select(type == "object" and (.debrids | type) == "array"
            and all(.queue, .active_streams, .mount, .storage; type == "object"))'
}

reacquire_states() {
    fetch /api/arr/reacquire/jobs | jq -ce '
        (if type == "object" then .jobs else . end)
        | select(type == "array") | map(.status // "unknown")'
}

torrent_states() {
    local page=1 body
    while [ "$page" -le 50 ]; do
        body="$(fetch "/api/torrents?limit=100&page=$page")" || return 1
        jq -ce '
            (if type == "object" then select((.has_next | type) == "boolean") | .torrents else . end)
            | select(type == "array") | map(.state // .status // "unknown")' <<< "$body" || return 1
        jq -e 'type == "object" and .has_next == true' <<< "$body" > /dev/null || return 0
        page=$((page + 1))
    done
    echo "decypharr-metrics: more than 50 pages of torrents" >&2
    return 1
}

render() {
    jq -nr '
        def num:
            if type == "number" then .
            elif type == "boolean" then (if . then 1 else 0 end)
            else error("expected a number, got \(type)") end;
        def labels:
            if . == {} then ""
            else "{" + (to_entries | map("\(.key)=\(.value | tostring | tojson)") | join(",")) + "}" end;
        def gauge($name; samples):
            "# TYPE \($name) gauge",
            (samples | "\($name)\(.[0] | labels) \(.[1] | num)");
        def epoch:
            if . == null then 0
            else [(sub("\\.[0-9]+"; "") | fromdateiso8601), 0] | max end;

        input as $repair | input as $stats | input as $states | input as $jobs
        | (if $repair == null then empty else
            $repair
            | (.breaker // []) as $breaker
            | gauge("decypharr_repair_enabled"; [{}, .enabled]),
              gauge("decypharr_repair_health";
                  ("healthy", "broken", "held", "unknown", "repairing", "unsupported", "stale") as $s
                  | [{state: $s}, .health_counts[$s] // 0]),
              gauge("decypharr_repair_next_run_seconds"; [{}, (.next_run_at | epoch)]),
              gauge("decypharr_repair_last_run_completed_seconds"; [{}, (.last_run.completed_at | epoch)]),
              gauge("decypharr_repair_last_run_stat";
                  select(.last_run.stats != null)
                  | ("candidates", "probed", "healthy", "broken", "repaired", "held", "repair_failed", "unknown") as $s
                  | [{stat: $s}, .last_run.stats[$s] // 0]),
              gauge("decypharr_repair_breaker_active";
                  $breaker | map({provider, class, state}) | unique[] | [., 1]),
              gauge("decypharr_repair_breaker_count"; [{}, ($breaker | length)])
          end),
          (if $stats == null then empty else
            $stats
            | [(.debrids // [])[]
                | {name: .profile.name, accounts: (.accounts // [])}
                | select(.name != null)]
            | unique_by(.name) as $debrids
            | $stats
            | gauge("decypharr_queue"; ("pending", "active") as $s | [{state: $s}, .queue[$s]]),
              gauge("decypharr_active_streams"; [{}, .active_streams.count]),
              gauge("decypharr_mount_ready"; [{}, .mount.ready // false]),
              gauge("decypharr_debrid_accounts";
                  $debrids[] | (true, false) as $off
                  | [{debrid: .name, disabled: $off},
                     ([.accounts[] | select((.disabled // false) == $off)] | length)]),
              gauge("decypharr_debrid_active_links";
                  $debrids[] | [{debrid: .name},
                      ([.accounts[] | select((.disabled // false) == false) | .links_count // 0] | add // 0)]),
              gauge("decypharr_usenet_pool_connections";
                  .usenet.pool | select(. != null)
                  | ["active", .active], ["idle", .idle], ["max", .max_connections]
                  | [{state: .[0]}, .[1]]),
              gauge("decypharr_vfs_cache_bytes"; [{}, .mount.detail.cache_total_size] | select(.[1] != null)),
              gauge("decypharr_vfs_cache_max_bytes"; [{}, .mount.detail.cache_max_size] | select(.[1] != null)),
              gauge("decypharr_vfs_cache_hit_ratio"; [{}, .mount.detail.cache_cache_hit_rate] | select(.[1] != null)),
              gauge("decypharr_storage_entries"; [{}, .storage.total_entries]),
              gauge("decypharr_storage_db_bytes"; [{}, .storage.db_size])
          end),
          (if $states == null then empty else
            gauge("decypharr_torrents";
                $states | group_by(.)[] | [{state: .[0]}, length])
          end),
          (if $jobs == null then empty else
            gauge("decypharr_reacquire_jobs";
                $jobs | group_by(.)[] | [{status: .[0]}, length])
          end)
    '
}

success=1
repair="$(repair_status)" || {
    repair=null
    success=0
}
stats="$(debug_stats)" || {
    stats=null
    success=0
}
states="$(torrent_states | jq -sc 'add // []')" || {
    states=null
    success=0
}
jobs="$(reacquire_states)" || {
    jobs=null
    success=0
}

if ! printf '%s\n' "$repair" "$stats" "$states" "$jobs" | render > "$tmp"; then
    echo "decypharr-metrics: unexpected API response" >&2
    : > "$tmp"
    success=0
fi

cat >> "$tmp" << METRICS
# TYPE decypharr_metrics_scrape_success gauge
decypharr_metrics_scrape_success $success
# TYPE decypharr_metrics_scrape_timestamp_seconds gauge
decypharr_metrics_scrape_timestamp_seconds $(date +%s)
METRICS

chmod 0644 "$tmp"
mv "$tmp" "$TEXTFILE_DIR/decypharr.prom"
