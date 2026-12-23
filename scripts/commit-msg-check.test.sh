#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
checker="${script_dir}/commit-msg-check.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

expect_pass() {
    local name="$1"
    local msg="$2"
    printf '%s\n' "$msg" > "$tmp/msg"
    if ! bash "$checker" "$tmp/msg" 2> "$tmp/err"; then
        echo "FAIL ($name): expected pass, got: $(cat "$tmp/err")" >&2
        exit 1
    fi
}

expect_fail() {
    local name="$1"
    local msg="$2"
    local needle="$3"
    printf '%s\n' "$msg" > "$tmp/msg"
    if bash "$checker" "$tmp/msg" 2> "$tmp/err"; then
        echo "FAIL ($name): expected failure for: $msg" >&2
        exit 1
    fi
    if ! grep -qiF "$needle" "$tmp/err"; then
        echo "FAIL ($name): expected '$needle' in: $(cat "$tmp/err")" >&2
        exit 1
    fi
}

expect_pass "valid-simple" "secrets: rotate Incus client certificate"
expect_pass "valid-host-scope" "minz-media-0: add custom library metadata backup"
expect_pass "valid-short-host-scope" "media-0: add custom library metadata backup"
expect_pass "valid-path-scope" "tofu/app: add TorrentsCSV and Usenet-Crawler indexers"
expect_pass "valid-technical-numbers" "home-nix-0: add 100 GiB NVMe ext4 loop cache for Decypharr"
expect_pass "valid-body-and-comments" $'pki: generate new Root and Intermediate CA\n\nSwitch ca.yaml encryption to offline recovery key.\n# Please enter the commit message\n# OPS-99 in comment must be ignored'
expect_pass "valid-verbose-scissors" $'secrets: rotate database password\n\n# ------------------------ >8 ------------------------\ndiff --git a/docs/roadmap.md b/docs/roadmap.md\n+OPS-99 Wave 7 Batch 0'

expect_fail "bad-scope-parens" "pki(8c): generate new CA" "subject must follow"
expect_fail "bad-no-scope" "rotate Incus client certificate" "subject must follow"
expect_fail "bad-uppercase-scope" "Secrets: rotate key" "subject must follow"
expect_fail "bad-roadmap-subject" "secrets: drop unused curseforge key (OPS-6)" "roadmap identifier"
expect_fail "bad-roadmap-scope" "host-15: enforce Minecraft allowlist" "roadmap identifier"
expect_fail "bad-roadmap-body" $'pki: tighten sops policy\n\nImplements SEC-28.' "roadmap identifier"
expect_fail "bad-wave" "ops: finish Wave 7 automation" "plan/wave/batch/phase/round/cluster"
expect_fail "bad-batch" "secrets: rotate Batch 0 credentials" "plan/wave/batch/phase/round/cluster"
expect_fail "bad-phase" "home-nix-0: add NVMe cache (Phase 1)" "plan/wave/batch/phase/round/cluster"
expect_fail "bad-round" "secrets: apply Round 4 key changes" "plan/wave/batch/phase/round/cluster"
expect_fail "bad-section" "wireguard: prep Section 8 rotation" "plan/wave/batch/phase/round/cluster"
expect_fail "bad-paren-8a" "secrets: rotate Incus cert (8a)" "section code in parentheses"
expect_fail "bad-coauthor" $'secrets: rotate key\n\nCo-Authored-By: Claude <noreply@anthropic.com>' "Co-Authored-By"

repo="$tmp/repo"
git init -q "$repo"
git -C "$repo" config user.email "test@example.com"
git -C "$repo" config user.name "Test"
touch "$repo/a"
git -C "$repo" add a
git -C "$repo" commit -q -m "repo: initial setup"
base=$(git -C "$repo" rev-parse HEAD)
echo 1 > "$repo/a"
git -C "$repo" commit -q -am "secrets: rotate client certificate"
good=$(git -C "$repo" rev-parse HEAD)
if ! (cd "$repo" && bash "$checker" --range "$base" "$good" 2> "$tmp/err"); then
    echo "FAIL (range-pass): $(cat "$tmp/err")" >&2
    exit 1
fi

echo 2 > "$repo/a"
git -C "$repo" commit -q -am "secrets: rotate Batch 0 key (SEC-28)"
bad=$(git -C "$repo" rev-parse HEAD)
if (cd "$repo" && bash "$checker" --range "$base" "$bad" 2> "$tmp/err"); then
    echo "FAIL (range-fail): expected failure" >&2
    exit 1
fi
grep -qiF "roadmap identifier" "$tmp/err"
grep -qiF "plan/wave/batch/phase/round/cluster" "$tmp/err"
