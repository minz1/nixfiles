#!/usr/bin/env bash
set -euo pipefail

: "${ATTIC_PUSH_TOKEN:?ATTIC_PUSH_TOKEN not set}"
repo=$(git rev-parse --show-toplevel)
paths_file="${RUNNER_TEMP:-/tmp}/attic-paths.txt"
attic_host=$(fleet host attic)
attic_ip=$(fleet address "$attic_host")

if [ ! -s "$paths_file" ]; then
    echo "No built paths to push."
    exit 0
fi

if ! grep -q " ${attic_host}.internal\$" /etc/hosts; then
    echo "${attic_ip} ${attic_host}.internal" >> /etc/hosts
fi
cp "${repo}/hosts/minz-pki-0/root_ca.crt" /usr/local/share/ca-certificates/minz-pki-0-root.crt
update-ca-certificates

config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/attic"
mkdir -p "$config_dir"
umask 077
printf '%s' "$ATTIC_PUSH_TOKEN" > "${config_dir}/token"
cat > "${config_dir}/config.toml" << CONF
default-server = "homelab"

[servers.homelab]
endpoint = "https://${attic_host}.internal/"
token-file = "${config_dir}/token"
CONF

for attempt in 1 2 3; do
    if attic push homelab --stdin --ignore-upstream-cache-filter < "$paths_file"; then
        exit 0
    fi
    echo "attic push attempt ${attempt} failed" >&2
    sleep 30
done
exit 1
