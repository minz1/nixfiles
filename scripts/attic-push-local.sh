#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -eq 0 ]; then
    echo "usage: attic-push-local <store path>..." >&2
    exit 64
fi

repo=$(git rev-parse --show-toplevel) || exit 1
attic_host=$(fleet host attic) || exit 1
attic_ip=$(fleet address "$attic_host") || exit 1

if ! curl -fsS --max-time 5 "https://${attic_ip}/homelab/nix-cache-info" > /dev/null; then
    echo "Attic cache unreachable at https://${attic_ip}/homelab; use SKIP_ATTIC_PUSH=1 if that's expected" >&2
    exit 2
fi

inherited=$(nix path-info --json --json-format 1 -r "$@" | jq -r '
    to_entries[]
    | select(any(.value.signatures[]?; startswith("homelab:")))
    | .key
' | sort)
if [ -n "$inherited" ]; then
    count=$(wc -l <<< "$inherited")
    echo "Refusing to push to Attic: ${count} closure path(s) carry a homelab: signature (previously substituted from Attic, not locally built):" >&2
    while IFS= read -r path; do
        echo "  ${path}" >&2
    done <<< "$inherited"
    echo "Rebuild them without Attic (nix build --rebuild --option substituters https://cache.nixos.org/ or delete and rebuild) before pushing." >&2
    exit 1
fi

umask 077
ram_base=$(find_ram_dir) || exit 1
ram_dir=$(mktemp -d "${ram_base}/attic-push.XXXXXX") || exit 1
trap 'rm -rf "$ram_dir"' EXIT
mkdir "${ram_dir}/attic"

token_file="${repo}/secrets/attic-push.env"
token_key='["ATTIC_PUSH_TOKEN"]'
if [ ! -f "$token_file" ]; then
    token_file="${repo}/secrets/shared/forgejo.yaml"
    token_key='["attic_push_token"]'
fi
if ! sops decrypt --extract "$token_key" "$token_file" > "${ram_dir}/attic/token" || [ ! -s "${ram_dir}/attic/token" ]; then
    echo "Could not read the Attic push token from ${token_file}" >&2
    exit 1
fi

cat > "${ram_dir}/attic/config.toml" << CONF
default-server = "homelab"

[servers.homelab]
endpoint = "https://${attic_host}.internal/"
token-file = "${ram_dir}/attic/token"
CONF
export XDG_CONFIG_HOME="$ram_dir"

attempts=3
for ((i = 1; i <= attempts; i++)); do
    if attic push homelab --ignore-upstream-cache-filter "$@"; then
        exit 0
    fi
    echo "attic push failed (attempt ${i}/${attempts})" >&2
    [ "$i" -lt "$attempts" ] || break
    sleep "${ATTIC_PUSH_RETRY_DELAY:-10}"
done
exit 1
