#!/usr/bin/env bash
set -uo pipefail

hosts=("$@")
out_dir="${RUNNER_TEMP:-/tmp}"
paths_file="${out_dir}/attic-paths.txt"
failed_file="${out_dir}/build-failed.txt"
: > "$paths_file"
: > "$failed_file"

if [ "${#hosts[@]}" -eq 0 ]; then
    echo "No affected hosts; nothing to build."
    exit 0
fi

for host in "${hosts[@]}"; do
    echo "::group::build ${host}"
    if path=$(nix build --no-update-lock-file --keep-going --no-link --print-out-paths \
        ".#nixosConfigurations.${host}.config.system.build.toplevel"); then
        echo "$path" >> "$paths_file"
    else
        echo "$host" >> "$failed_file"
    fi
    echo "::endgroup::"
done

built=$(wc -l < "$paths_file")
echo "Built ${built} of ${#hosts[@]} hosts."
if [ -s "$failed_file" ]; then
    echo "Failed: $(tr '\n' ' ' < "$failed_file")"
fi
