#!/usr/bin/env bash
set -euo pipefail

die() {
    echo "media-api-remote: $1" >&2
    exit 1
}

args=()
position=0
for arg in "$@"; do
    if [ "$arg" != --write ]; then
        position=$((position + 1))
        [ "$position" -le 4 ] || die "too many arguments; quote the body as one argument"
        if [ "$position" -eq 4 ]; then
            case "$arg" in
                -) ;;
                @*) exec < "${arg#@}" ;;
                *) exec <<< "$arg" ;;
            esac
            arg=-
        fi
    fi
    [[ ! $arg =~ [[:cntrl:]] ]] || die "arguments must not contain control characters"
    args+=("$arg")
done

target=$(fleet target minz-media-0)
command="sudo -n media-api"
for arg in "${args[@]}"; do
    command+=" $(printf '%q' "$arg")"
done
exec ssh "$target" "$command"
