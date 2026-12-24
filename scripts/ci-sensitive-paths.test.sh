#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/ci-sensitive-paths.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

repo="$work/repo"
mkdir -p "$repo/hosts/a" "$repo/common" "$repo/.forgejo/workflows" "$repo/pkgs"
git -C "$repo" init -q -b main
git -C "$repo" config user.email test@example.com
git -C "$repo" config user.name test
git -C "$repo" config commit.gpgsign false

commit() {
    git -C "$repo" add -A
    git -C "$repo" commit -q -m "$1"
    git -C "$repo" rev-parse HEAD
}
fail() {
    echo "FAIL: $1: $(cat "$work/out")" >&2
    exit 1
}
run() {
    (cd "$repo" && bash "$script" "$@") > "$work/out" 2>&1 || fail "exited non-zero for args: $*"
}
has() { grep -qxF -- "$1" "$work/out"; }
quiet() { ! grep -q '^::warning' "$work/out"; }

printf '{\n  networking.firewall.allowedTCPPorts = [\n    80\n  ];\n}\n' > "$repo/hosts/a/default.nix"
printf '{\n  src = fetchFromGitHub {\n    owner = "example";\n    rev = "v1";\n    hash = "sha256-aaa";\n  };\n}\n' > "$repo/pkgs/tool.nix"
c1=$(commit "init")

run "" "$c1"
has "::warning::unable to resolve a base commit for '$c1'; sensitive paths not checked" || fail "1: root commit without parent must warn"

echo '# note' >> "$repo/hosts/a/unrelated.nix"
c2=$(commit "benign")
export GITHUB_STEP_SUMMARY="$work/summary"
run "$c1" "$c2"
quiet || fail "2: benign change warns"
has "no sensitive changes between $c1 and $c2" || fail "2: message"
[ ! -e "$work/summary" ] || fail "2: summary written for a benign change"
unset GITHUB_STEP_SUMMARY

echo '{ a = 1; }' > "$repo/common/ssh-keys.nix"
echo 'on: push' > "$repo/.forgejo/workflows/x.yaml"
c3=$(commit "sensitive paths")
run "$c2" "$c3"
has "::warning file=common/ssh-keys.nix::Sensitive change (sensitive path)" || fail "3: ssh-keys warning"
has "::warning file=.forgejo/workflows/x.yaml::Sensitive change (sensitive path)" || fail "3: workflow warning"
[ "$(grep -c '^::warning' "$work/out")" = 2 ] || fail "3: warning count"
cp "$work/out" "$work/explicit"
run
cmp -s "$work/out" "$work/explicit" || fail "3: default range differs from HEAD~1 HEAD"

printf '{\n  networking.firewall.allowedTCPPorts = [\n    80\n    2222\n  ];\n}\n' > "$repo/hosts/a/default.nix"
printf '{\n  src = fetchFromGitHub {\n    owner = "example";\n    rev = "v2";\n    hash = "sha256-bbb";\n  };\n}\n' > "$repo/pkgs/tool.nix"
c4=$(commit "multiline sensitive edits")
export GITHUB_STEP_SUMMARY="$work/summary"
echo existing > "$work/summary"
run "$c3" "$c4"
has "::warning file=hosts/a/default.nix::Sensitive change (firewall)" || fail "4: multiline firewall edit missed"
has "::warning file=pkgs/tool.nix::Sensitive change (external fetch)" || fail "4: multiline fetcher rev/hash edit missed"
grep -qxF existing "$work/summary" || fail "4: summary overwritten"
grep -qxF "| \`hosts/a/default.nix\` | firewall |" "$work/summary" || fail "4: summary row"
unset GITHUB_STEP_SUMMARY

git -C "$repo" mv common/ssh-keys.nix common/moved.nix
c5=$(commit "rename sensitive path")
run "$c4" "$c5"
has "::warning file=common/ssh-keys.nix::Sensitive change (sensitive path)" || fail "5: renamed sensitive file missed"

run "" "$c5"
has "::warning file=common/ssh-keys.nix::Sensitive change (sensitive path)" || fail "6: empty base did not fall back to parent commit"
run 0000000000000000000000000000000000000000 "$c5"
has "::warning file=common/ssh-keys.nix::Sensitive change (sensitive path)" || fail "7: zero sha base did not fall back to parent commit"

git -C "$repo" checkout -q -b feature "$c4"
echo 'x = 1;' > "$repo/hosts/a/feature.nix"
cf=$(commit "benign feature")
git -C "$repo" checkout -q main
run --merge-base "$c5" "$cf"
quiet || fail "8: advanced main branch leaked into PR merge-base diff"
run "$c5" "$cf"
has "::warning file=common/ssh-keys.nix::Sensitive change (sensitive path)" || fail "9: direct push rollback diff missed sensitive change"

weird=$'.forgejo/workflows/a`b\n::error::inject.yaml'
echo 'on: push' > "$repo/$weird"
c6=$(commit "weird filename")
export GITHUB_STEP_SUMMARY="$work/summary-weird"
run "$c5" "$c6"
! grep -qxF '::error::inject.yaml' "$work/out" || fail "10: raw newline injected console line"
has "::warning file=.forgejo/workflows/a\`b%0A%3A%3Aerror%3A%3Ainject.yaml::Sensitive change (sensitive path)" || fail "10: annotation not escaped"
expected_md="| \`\` .forgejo/workflows/a\`b\\n::error::inject.yaml \`\` | sensitive path |"
grep -qxF "$expected_md" "$work/summary-weird" || fail "10: markdown path not escaped"
unset GITHUB_STEP_SUMMARY

listed=(
    flake.lock AGENTS.md CLAUDE.md
    scripts/deploy-phased.sh scripts/deploy-retry.sh
    modules/home/agents.nix
    modules/nixos/common.nix modules/nixos/agent-heartbeat.nix
    hosts/minz-{attic,authentik,broker,home-nix,pki}-0/configuration.nix hosts/minz-pki-0/deep/file
    common/topology.nix common/contracts.nix common/services.nix
    common/broker-passkeys.nix common/ssh-host-keys.nix common/release-signers
    modules/nixos/broker-target.nix pkgs/minz-broker/main.go pkgs/deploy-txn/main.go
    scripts/sops_policy_check.py
    tofu/app/broker.tf tofu/app/mfa.tf tofu/app/opkssh.tf
    tofu/infra/acls.tf tofu/infra/dns.tf tofu/infra/vultr.tf
)
unlisted=(
    docs/AGENTS.md scripts/redeploy-notes.sh modules/nixos/backups.nix modules/home/dev.nix
    hosts/minz-media-0/configuration.nix common/pins.nix scripts/sops_policy_check_test.py
    tofu/app/arr.tf pkgs/minz-broker-notes.md
)
for path in "${listed[@]}" "${unlisted[@]}"; do
    mkdir -p "$repo/$(dirname "$path")"
    echo x > "$repo/$path"
done
c7=$(commit "agent and deploy files")
run "$c6" "$c7"
for path in "${listed[@]}"; do
    has "::warning file=$path::Sensitive change (sensitive path)" || fail "11: $path missed"
done
[ "$(grep -c "^::warning" "$work/out")" = "${#listed[@]}" ] || fail "11: unlisted path flagged"

echo "ci-sensitive-paths.test.sh: all cases passed"
