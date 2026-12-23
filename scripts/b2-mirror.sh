#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

flag="${B2_MIRROR_OVERRIDE_FLAG:-/run/b2-mirror.allow-deletes}"
override=0
if [ -e "$flag" ]; then
    rm -- "$flag"
    override=1
    echo "b2-mirror: override flag consumed, deletion guards are off for this run only" >&2
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

refuse() {
    echo "b2-mirror: REFUSING to sync $1: $2" >&2
    return 1
}

list() {
    rclone lsf -R --files-only --format sp "$@"
}

totals() {
    awk -F';' '{ n++; b += $1 } END { printf "%d %.0f\n", n, b }' "$1"
}

names() {
    sed 's/^[0-9-]*;//' "$1" | sort
}

mirror() {
    local src="$1" dst="$2" required="$3" max_delete="$4"
    shift 4
    local src_count src_bytes dst_count dst_bytes pending missing

    list "$@" "$src" > "$work/src" || {
        refuse "$src" "source cannot be listed"; return 1
    }
    list "$@" "$dst" > "$work/dst" || {
        refuse "$src" "destination $dst cannot be listed"; return 1
    }
    read -r src_count src_bytes < <(totals "$work/src") || return 1
    read -r dst_count dst_bytes < <(totals "$work/dst") || return 1
    names "$work/src" > "$work/src.names" || return 1
    names "$work/dst" > "$work/dst.names" || return 1
    comm -13 "$work/src.names" "$work/dst.names" > "$work/pending" || return 1
    pending="$(wc -l < "$work/pending")"
    echo "b2-mirror: $src has $src_count objects, $src_bytes bytes; $dst has $dst_count objects, $dst_bytes bytes; $pending to delete"

    if [ "$src_count" -eq 0 ] || [ "$src_bytes" -eq 0 ]; then
        refuse "$src" "source is empty"
        return 1
    fi

    local limit=()
    if [ "$override" -eq 0 ]; then
        if ((src_count * 4 < dst_count * 3)); then
            refuse "$src" "object count is more than 25% below $dst"
            return 1
        fi
        if ((src_bytes * 4 < dst_bytes * 3)); then
            refuse "$src" "size is more than 25% below $dst"
            return 1
        fi
        if ! awk -v re="$required" '$0 ~ re { found = 1 } END { exit !found }' "$work/src.names"; then
            refuse "$src" "source is missing any required file matching $required"
            return 1
        fi
        missing="$(awk -v re="$required" '$0 ~ re' "$work/pending")" || return 1
        if [ -n "$missing" ]; then
            refuse "$src" "files that must never disappear are gone from the source: ${missing//$'\n'/ }"
            return 1
        fi
        if ((pending > max_delete)); then
            refuse "$src" "$pending deletions exceed the limit of $max_delete"
            return 1
        fi
        limit=(--max-delete "$max_delete")
    fi

    rclone sync "$src" "$dst" "$@" "${limit[@]}" --checkers 8 --transfers 4
}

status=0
mirror rustfs:backups b2:minz-homelab-backups '^[^/]+/[^/]+/(config$|keys/)' 1500 \
    --exclude "/tofu-state/**" || status=1
mirror rustfs:tofu-state b2:minz-homelab-backups/tofu-state '[.]tfstate$' 0 \
    --exclude "*.tflock" || status=1

if [ "$status" -ne 0 ] && [ "$override" -eq 0 ]; then
    echo "b2-mirror: if the deletions are intended, run: sudo touch $flag && sudo systemctl start b2-mirror.service" >&2
fi
exit "$status"
