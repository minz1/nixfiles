#!/usr/bin/env bash
set -uo pipefail

use_merge_base=0
if [ "${1:-}" = "--merge-base" ]; then
    use_merge_base=1
    shift
fi

before="${1-HEAD~1}"
after="${2-HEAD}"
if [ "${3:-}" = "--merge-base" ]; then
    use_merge_base=1
fi
zero_sha="0000000000000000000000000000000000000000"

warn_skip() {
    echo "::warning::$1; sensitive paths not checked"
    echo "$1; sensitive paths not checked"
    exit 0
}

escape_console() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//$'\r'/\\r}"
    value="${value//$'\n'/\\n}"
    printf '%s' "$value"
}

escape_annotation() {
    local value="$1"
    value="${value//%/%25}"
    value="${value//$'\r'/%0D}"
    value="${value//$'\n'/%0A}"
    value="${value//:/%3A}"
    value="${value//,/%2C}"
    printf '%s' "$value"
}

format_md_path() {
    local value="$1" q=$'\x60' fence
    value=$(escape_console "$value")
    value="${value//|/\\|}"
    if [[ "$value" == *"$q"* ]]; then
        fence="$q$q"
        while [[ "$value" == *"$fence"* ]]; do
            fence+="$q"
        done
        printf '%s %s %s' "$fence" "$value" "$fence"
    else
        printf '%s%s%s' "$q" "$value" "$q"
    fi
}

repo=$(git rev-parse --show-toplevel) || warn_skip "not in a git checkout"
head=$(git -C "$repo" rev-parse --verify --quiet "${after}^{commit}") || warn_skip "'${after}' is not a commit in this checkout"

base=""
if [ -n "$before" ] && [ "$before" != "$zero_sha" ]; then
    if resolved=$(git -C "$repo" rev-parse --verify --quiet "${before}^{commit}"); then
        if [ "$use_merge_base" -eq 1 ]; then
            if mb=$(git -C "$repo" merge-base "$resolved" "$head" 2> /dev/null) && [ -n "$mb" ]; then
                base="$mb"
            else
                base="$resolved"
            fi
        else
            base="$resolved"
        fi
    fi
fi

if [ -z "$base" ]; then
    if parent=$(git -C "$repo" rev-parse --verify --quiet "${head}^^{commit}"); then
        base="$parent"
        echo "base '${before:-empty}' unavailable; falling back to parent commit ${base}"
    else
        warn_skip "unable to resolve a base commit for '${head}'"
    fi
fi

diff_opts=(--no-color --no-ext-diff --no-textconv --no-renames)
content_categories=("firewall" "sudo" "hardening" "caddy auth" "external fetch")
content_patterns=(
    'allowedTCPPorts|allowedUDPPorts|allowedTCPPortRanges|allowedUDPPortRanges|fleetTCPPorts|trustedInterfaces|extraInputRules|openFirewall'
    'security\.sudo|wheelNeedsPassword|sudoers'
    'mkHardened|SystemCallFilter|privateUsers|capabilityBoundingSet|ambientCapabilities|CapabilityBoundingSet|AmbientCapabilities|ProtectSystem|ProtectHome|PrivateTmp|PrivateDevices|NoNewPrivileges|DynamicUser|RestrictAddressFamilies|ReadWritePaths|InaccessiblePaths|BindPaths'
    'forward_auth|client_authentication|clientAuth|allowedClientNodes|allowedSources|strict_sni_host'
    'fetch(url|FromGitHub|FromGitLab|git|Git|Tree|Tarball|patch|zip|Crate|Pypi|NpmDeps|GoModule)'
)

names_file=$(mktemp) || warn_skip "mktemp failed"
trap 'rm -f "$names_file"' EXIT
if ! git -C "$repo" diff "${diff_opts[@]}" --name-only -z "$base" "$head" > "$names_file"; then
    warn_skip "git diff failed"
fi

paths=()
reasons=()
while IFS= read -r -d '' path; do
    [ -n "$path" ] || continue
    found=()
    case "$path" in
        common/ssh-keys.nix | .sops.yaml | flake.nix | flake.lock | AGENTS.md | CLAUDE.md | \
            common/wireguard.nix | scripts/deploy-* | modules/home/agents.nix | \
            modules/nixos/common.nix | modules/nixos/agent*.nix | modules/nixos/opkssh.nix | \
            modules/nixos/admin-ssh.nix | modules/nixos/auth-pin.nix | \
            modules/nixos/internal-proxy.nix | modules/lib/hardening.nix | \
            hosts/minz-attic-0/* | hosts/minz-authentik-0/* | hosts/minz-broker-0/* | \
            hosts/minz-home-nix-0/* | hosts/minz-pki-0/* | \
            common/topology.nix | common/contracts.nix | common/services.nix | \
            common/broker-passkeys.nix | common/ssh-host-keys.nix | common/release-signers | \
            modules/nixos/broker-target.nix | pkgs/minz-broker/* | pkgs/deploy-txn/* | \
            scripts/sops_policy_check.py | tofu/app/broker.tf | tofu/app/mfa.tf | tofu/app/opkssh.tf | \
            tofu/infra/acls.tf | tofu/infra/dns.tf | tofu/infra/vultr.tf | .forgejo/workflows/*)
            found+=("sensitive path")
            ;;
    esac
    if diff_text=$(git -C "$repo" diff "${diff_opts[@]}" -U15 "$base" "$head" -- ":(literal)$path"); then
        scoped=$(printf '%s\n' "$diff_text" | grep -avE '^(diff --git |index |--- |\+\+\+ |@@ )' || true)
        for i in "${!content_patterns[@]}"; do
            if [[ "$scoped" =~ ${content_patterns[i]} ]]; then
                found+=("${content_categories[i]}")
            fi
        done
    else
        echo "::warning file=$(escape_annotation "$path")::Failed to diff file while checking sensitive paths"
    fi
    if [ "${#found[@]}" -gt 0 ]; then
        printf -v joined '%s, ' "${found[@]}"
        paths+=("$path")
        reasons+=("${joined%, }")
    fi
done < "$names_file"

if [ "${#paths[@]}" -eq 0 ]; then
    echo "no sensitive changes between ${base} and ${head}"
    exit 0
fi

echo "sensitive changes between ${base} and ${head}:"
printf '%-50s %s\n' PATH CATEGORIES
for i in "${!paths[@]}"; do
    printf '%-50s %s\n' "$(escape_console "${paths[i]}")" "${reasons[i]}"
done
for i in "${!paths[@]}"; do
    echo "::warning file=$(escape_annotation "${paths[i]}")::Sensitive change (${reasons[i]})"
done

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
        printf '### Sensitive changes\n\n| Path | Categories |\n| --- | --- |\n'
        for i in "${!paths[@]}"; do
            printf "| %s | %s |\n" "$(format_md_path "${paths[i]}")" "${reasons[i]}"
        done
    } >> "$GITHUB_STEP_SUMMARY"
fi
exit 0
