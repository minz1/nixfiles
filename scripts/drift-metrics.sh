#!/usr/bin/env bash
set -euo pipefail

textfile="$TEXTFILE_DIR/drift.prom"
tmp=$(mktemp "$TEXTFILE_DIR/.drift.XXXXXX")
trap 'rm -f "$tmp"' EXIT

declare -A interface_address=()

escape_label() {
    local LC_ALL=C value="$1" char i
    for ((i = 0; i < ${#value}; i++)); do
        char="${value:i:1}"
        case "$char" in
            \\) char="\\\\\\\\" ;;
            \") char='\"' ;;
            [!\ -~]) printf -v char '\\\\x%02x' "'$char" ;;
        esac
        printf '%s' "$char"
    done
}

expected() {
    local proto="$1" address="$2" interface="$3" port="$4" uid="$5"
    local want_proto want_address want_port want_uid
    while read -r want_proto want_address want_port want_uid; do
        [ "$want_proto" = "$proto" ] || continue
        [ "$want_port" = "*" ] || [ "$want_port" = "$port" ] || continue
        [ "$want_uid" = "*" ] || [ "$want_uid" = "$uid" ] || continue
        case "$want_address" in
            "*" | "$address" | "%$interface") return 0 ;;
            %*) [ -z "${interface_address["${want_address#%} $address"]:-}" ] || return 0 ;;
        esac
    done < "$EXPECTED_LISTENERS"
    return 1
}

listeners() {
    local raw sockets addresses proto local_address uid bind address interface port count=0
    raw=$(ss -H -tulne)
    sockets=$(awk '{ print $1, $5, ($7 ~ /^uid:/ ? substr($7, 5) : 0) }' <<< "$raw" | sort -u)
    for proto in tcp udp; do
        if [[ $'\n'"$sockets" != *$'\n'"$proto "* ]]; then
            echo "drift-metrics: ss listed no $proto sockets" >&2
            return 1
        fi
    done
    addresses=$(ip -o addr show | awk '{ sub(/\/.*/, "", $4); print $2, $4 }')
    while read -r interface address; do
        interface_address["$interface $address"]=1
    done <<< "$addresses"

    echo "# TYPE homelab_unexpected_listener gauge"
    while read -r proto local_address uid; do
        bind="${local_address%:*}"
        port="${local_address##*:}"
        address="${bind%%%*}"
        address="${address#[}"
        address="${address%]}"
        interface=""
        [[ "$bind" != *%* ]] || interface="${bind#*%}"
        case "$address" in
            127.* | ::1 | ::ffff:127.*) continue ;;
        esac
        if expected "$proto" "$address" "$interface" "$port" "$uid"; then continue; fi
        count=$((count + 1))
        echo "homelab_unexpected_listener{proto=\"$proto\",address=\"$(escape_label "$bind")\",port=\"$port\",uid=\"$uid\"} 1"
    done <<< "$sockets"
    echo "# TYPE homelab_unexpected_listeners gauge"
    echo "homelab_unexpected_listeners $count"
}

key_file() {
    echo "homelab_key_file_ok{path=\"$(escape_label "$1")\"} $2"
}

trusted() {
    local path="$1" resolved owner mode
    [ ! -L "$path" ] || return 1
    resolved=$(realpath -e -- "$path" 2> /dev/null) || return 1
    [ "$resolved" = "$path" ] || return 1
    read -r owner mode <<< "$(stat -c '%u %a' -- "$path")"
    [ "$owner" = "$KEY_OWNER" ] && ((! (8#$mode & 8#022)))
}

key_files() {
    local path source dir ok
    local -a found
    local -A known=()
    echo "# TYPE homelab_key_file_ok gauge"
    while IFS=$'\t' read -r path source; do
        [ -n "$path" ] || continue
        known[$path]=1
        ok=0
        if [ "$source" = absent ]; then
            [ -e "$path" ] || [ -L "$path" ] || ok=1
        elif [ -f "$path" ] && trusted "$path" && cmp -s "$path" "$source"; then
            ok=1
        fi
        key_file "$path" "$ok"
    done < "$KEY_FILES"
    for dir in $KEY_DIRS; do
        if ! [ -d "$dir" ] || ! trusted "$dir"; then
            key_file "$dir" 0
            continue
        fi
        key_file "$dir" 1
        mapfile -d '' -t found < <(find "$dir" -mindepth 1 ! -type d -print0)
        wait "$!"
        for path in "${found[@]}"; do
            [ -n "${known[$path]:-}" ] || key_file "$path" 0
        done
    done
}

{
    listeners
    if [ -n "${KEY_FILES:-}" ]; then key_files; fi
} > "$tmp"
chmod 0644 "$tmp"
mv "$tmp" "$textfile"
