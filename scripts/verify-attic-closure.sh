#!/usr/bin/env bash
set -euo pipefail

if [ "${1:-}" = --fetch-one ]; then
    out="$3/$(basename "$4")"
    nix path-info --option narinfo-cache-negative-ttl 0 --option narinfo-cache-positive-ttl 0 \
        --store "$2" --json --json-format 1 "$4" > "$out" 2> /dev/null || rm -f "$out"
    exit 0
fi

repo=$(git rev-parse --show-toplevel)

host="${1:?usage: verify-attic-closure.sh <host> [<toplevel>]}"

# IP, not the .internal DNS name — Caddy's route match and atticd's allowed-hosts both
# accept it (hosts/minz-attic-0/configuration.nix), so this needs no DNS resolution on
# whatever machine runs it, unlike fleet NixOS hosts which get the name via extraHosts.
attic_host=$(fleet host attic)
attic_ip=$(fleet address "$attic_host")
attic_url="https://${attic_ip}/homelab"

if ! curl -fsS --max-time 5 "${attic_url}/nix-cache-info" > /dev/null \
    || ! nix store info --option narinfo-cache-meta-ttl 0 --store "$attic_url" > /dev/null 2>&1; then
    echo "Attic cache unreachable at $attic_url — use SKIP_ATTIC_VERIFY=1 if that's expected" >&2
    exit 2
fi

path="${2:-$(nix build --no-link --print-out-paths "${repo}#nixosConfigurations.${host}.config.system.build.toplevel")}"

local_json=$(nix path-info --json --json-format 1 -r "$path")

# Reviewed, pinned exceptions for builds that aren't bit-reproducible across machines
# (Rust codegen, bundled JS): "<store path> <Attic narHash>" per line. Pinning the hash means
# Attic serving different bytes for the same path later still fails.
allowlist="${repo}/scripts/attic-unreproducible.txt"
declare -A allowed=()
if [ -f "$allowlist" ]; then
    while read -r ap ah _; do
        [ -n "$ap" ] && [ "${ap:0:1}" != "#" ] && allowed["$ap"]="$ah"
    done < "$allowlist"
fi

remote_dir=$(mktemp -d)
trap 'rm -rf "$remote_dir"' EXIT
echo "$local_json" | jq -j 'to_entries[] | select(any(.value.signatures[]?; startswith("homelab:")) | not) | .key + "\u0000"' \
    | xargs -0 -r -n 1 -P "${ATTIC_VERIFY_JOBS:-16}" "$BASH" "$0" --fetch-one "$attic_url" "$remote_dir"

mismatches=()
allowlisted=0
checked=0
from_attic=0
while IFS=$'\t' read -r p local_hash signed; do
    if [ "$signed" = true ]; then
        from_attic=$((from_attic + 1))
        continue
    fi

    remote_file="$remote_dir/$(basename "$p")"
    [ -f "$remote_file" ] || continue
    remote_hash=$(jq -r --arg p "$p" '.[$p].narHash // empty' "$remote_file")
    [ -z "$remote_hash" ] && continue

    checked=$((checked + 1))
    if [ "$local_hash" != "$remote_hash" ]; then
        if [ "${allowed[$p]:-}" = "$remote_hash" ]; then
            allowlisted=$((allowlisted + 1))
        else
            mismatches+=("$p (local=$local_hash remote=$remote_hash)")
        fi
    fi
done < <(echo "$local_json" | jq -r 'to_entries[] | [.key, .value.narHash, any(.value.signatures[]?; startswith("homelab:"))] | @tsv')

if [ "${#mismatches[@]}" -gt 0 ]; then
    echo "Attic cache mismatch for $host — possible poisoned closure:" >&2
    printf '  %s\n' "${mismatches[@]}" >&2
    exit 1
fi

total=$(echo "$local_json" | jq 'keys | length')

echo "verify-attic-closure: $host OK ($checked of $total closure paths cross-checked against Attic, $allowlisted allowlisted, $from_attic substituted from Attic and NOT verified, the check is circular for them)"
