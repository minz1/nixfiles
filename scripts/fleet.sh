#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "usage: fleet hosts [--kind <kind> | --role <role>] | phases | target <host> | address <node> | host <service>" >&2
    exit 2
}

lookup() {
    jq -er --arg k "$2" ".${1}[\$k]${3:-} // empty" "$FLEET_JSON" || {
        echo "fleet: unknown host $2" >&2
        exit 1
    }
}

case "${1:-}" in
    hosts)
        case "$#" in
            1) jq -r '.targets | keys[]' "$FLEET_JSON" ;;
            3)
                case "$2" in
                    --kind) jq -r --arg k "$3" '.nodes as $n | .targets | keys[] | select($n[.].kind == $k)' "$FLEET_JSON" ;;
                    --role) jq -r --arg r "$3" '.nodes as $n | .targets | keys[] | select($n[.].roles | index($r))' "$FLEET_JSON" ;;
                    *) usage ;;
                esac
                ;;
            *) usage ;;
        esac
        ;;
    phases) jq -r '.phases[] | join(" ")' "$FLEET_JSON" ;;
    target)
        [ "$#" -eq 2 ] || usage
        lookup targets "$2"
        ;;
    address)
        [ "$#" -eq 2 ] || usage
        lookup addresses "$2"
        ;;
    host)
        [ "$#" -eq 2 ] || usage
        lookup services "$2" .host
        ;;
    *) usage ;;
esac
