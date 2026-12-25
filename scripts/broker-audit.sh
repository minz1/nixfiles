#!/usr/bin/env bash
set -euo pipefail

[ "$#" -eq 0 ] || {
    echo "usage: broker-audit" >&2
    exit 2
}

targets=$(fleet hosts --role brokered)
[ -n "$targets" ] || {
    echo "broker-audit: no host has the brokered role" >&2
    exit 1
}
broker=$(fleet host broker-ui)
pki=$(fleet host step-ca)

stage=$(mktemp -d -p "$(find_ram_dir)" broker-audit.XXXXXX)
trap 'rm -rf -- "$stage"' EXIT
mkdir "$stage/targets"

ssh "$(fleet target "$broker")" sudo broker-audit-export > "$stage/broker.json"
ssh "$(fleet target "$pki")" sudo cat /var/lib/broker-evidence/log.jsonl > "$stage/evidence.jsonl"
for host in $targets; do
    ssh -n "$(fleet target "$host")" \
        "sudo find /var/lib/deploy-txn/journal -maxdepth 1 -name '*.json' -exec cat {} +" \
        > "$stage/targets/$host"
done

python3 "$BROKER_AUDIT" "$stage"
