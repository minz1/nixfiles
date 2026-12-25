#!/usr/bin/env bash
user=minz1
home="/home/$user"
repo="$home/projects/nixfiles"
banner="$home/.cache/llm-agents-update"

as_user() {
    setpriv --reuid="$user" --regid=users --init-groups \
        env HOME="$home" USER="$user" LOGNAME="$user" "$@"
}

say() {
    echo "$1"
    as_user mkdir -p "$home/.cache"
    printf '%s\n' "$1" | as_user tee "$banner" > /dev/null
}

lock_rev() {
    jq -r '.nodes[.nodes.root.inputs["llm-agents"]].locked.rev' "$repo/flake.lock"
}

if pgrep -f 'deploy-rs|just deploy' > /dev/null; then
    echo "a deploy is running, skipping"
    exit 0
fi

dirty=$(as_user git -C "$repo" status --porcelain --untracked-files=no -- . ':!flake.lock')
if [ -n "$dirty" ]; then
    say "llm-agents auto-update skipped: nixfiles has uncommitted changes"
    exit 0
fi

saved=$(mktemp)
trap 'rm -f "$saved"' EXIT
cp "$repo/flake.lock" "$saved"

restore_lock() {
    as_user tee "$repo/flake.lock" < "$saved" > /dev/null
}

old=$(lock_rev)
if ! as_user nix flake update llm-agents --flake "$repo"; then
    restore_lock
    say "llm-agents auto-update failed to fetch: journalctl -u llm-agents-update"
    exit 1
fi
new=$(lock_rev)

if [ "$old" = "$new" ]; then
    echo "llm-agents already at $old"
    rm -f "$banner"
    exit 0
fi

if ! system=$(as_user nix build "$repo#nixosConfigurations.minz-desktop.config.system.build.toplevel" --no-link --print-out-paths); then
    restore_lock
    say "llm-agents auto-update failed to build, lock restored: journalctl -u llm-agents-update"
    exit 1
fi

nix-env -p /nix/var/nix/profiles/system --set "$system"
if ! "$system/bin/switch-to-configuration" switch; then
    say "llm-agents auto-update switch failed: journalctl -u llm-agents-update"
    exit 1
fi

echo "llm-agents $old -> $new, switched to $system"
rm -f "$banner"
