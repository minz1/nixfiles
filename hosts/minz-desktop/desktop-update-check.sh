#!/usr/bin/env bash
lock="$HOME/projects/nixfiles/flake.lock"
banner="$HOME/.cache/desktop-updates"

behind=()
for input in nixpkgs home-manager nixos-wsl; do
    IFS=$'\t' read -r owner repo ref locked < <(
        jq -r --arg i "$input" \
            '.nodes[.nodes.root.inputs[$i]] | [.original.owner, .original.repo, (.original.ref // "HEAD"), .locked.rev] | @tsv' \
            "$lock"
    )
    remote=$(git ls-remote "https://github.com/$owner/$repo" "$ref" | head -n1 | cut -f1)
    if [ -z "$remote" ]; then
        echo "could not read $owner/$repo $ref" >&2
        exit 1
    fi
    if [ "$remote" != "$locked" ]; then
        behind+=("$input")
    fi
done

if [ "${#behind[@]}" -gt 0 ]; then
    mkdir -p "$HOME/.cache"
    echo "Desktop updates available (${behind[*]}): cd ~/projects/nixfiles && just desktop-update" > "$banner"
else
    rm -f "$banner"
fi
