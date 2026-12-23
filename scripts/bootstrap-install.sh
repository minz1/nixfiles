#!/usr/bin/env bash
set -euo pipefail
repo=$(git rev-parse --show-toplevel)
NODE="$1"
IP="$2"
ram_dir="$(find_ram_dir)"
if [ ! -f "${ram_dir}/nixos-bootstrap-${NODE}/persist/etc/ssh/ssh_host_ed25519_key" ]; then
    echo "ERROR: no host key in RAM for ${NODE}. Run 'just bootstrap keygen ${NODE}' first." >&2
    exit 1
fi
nixos-anywhere \
    --flake "${repo}#${NODE}" \
    --extra-files "${ram_dir}/nixos-bootstrap-${NODE}" \
    --generate-hardware-config nixos-generate-config "${repo}/hosts/${NODE}/hardware-configuration.nix" \
    "root@${IP}"
rm -rf "${ram_dir}/nixos-bootstrap-${NODE}"
