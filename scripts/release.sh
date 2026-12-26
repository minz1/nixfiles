#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "usage: release [--allow-older] [<host>...]" >&2
    echo "Signs HEAD as the next release for these hosts, or for every brokered host." >&2
    exit 2
}

die() {
    echo "release: $*" >&2
    exit 1
}

allow_older=false
if [ "${1:-}" = --allow-older ]; then
    allow_older=true
    shift
fi
for argument in "$@"; do
    [[ $argument != -* ]] || usage
done

repo=$(git rev-parse --show-toplevel)
signers="$repo/common/release-signers"
key=${RELEASE_KEY:-$HOME/.ssh/id_ed25519_release}
prefix=refs/tags/broker-release/

known=$(fleet hosts)
control_plane=$(fleet hosts --role control-plane)
if [ "$#" -gt 0 ]; then
    hosts=$(printf '%s\n' "$@" | sort)
else
    hosts=$(fleet hosts --role brokered)
    [ -n "$hosts" ] || die "no host has the brokered role; name the hosts"
fi
[ -z "$(uniq -d <<< "$hosts")" ] || die "a host is named twice"
while IFS= read -r host; do
    grep -qxF -- "$host" <<< "$known" || die "unknown host: $host"
    ! grep -qxF -- "$host" <<< "$control_plane" || die "$host is a control-plane host, which the broker never deploys"
done <<< "$hosts"

[ -s "$signers" ] || die "common/release-signers has no release key yet"
[ -r "$key" ] || die "no release key at $key; set RELEASE_KEY"
changes=$(git -C "$repo" status --porcelain)
[ -z "$changes" ] || die "the working tree has uncommitted changes"

git -C "$repo" fetch --quiet --no-tags origin "+refs/heads/main:refs/remotes/origin/main"
commit=$(git -C "$repo" rev-parse --verify 'HEAD^{commit}')
git -C "$repo" merge-base --is-ancestor "$commit" refs/remotes/origin/main || die "$commit is not on origin/main"

last=0
listed=$(git -C "$repo" ls-remote --refs origin "${prefix}*")
while IFS=$'\t' read -r _ ref; do
    [ -n "$ref" ] || continue
    number=${ref#"$prefix"}
    [[ $number =~ ^[1-9][0-9]{0,14}$ ]] || die "origin has an unexpected release tag: $ref"
    [ "$number" -le "$last" ] || last=$number
done <<< "$listed"

if [ "$last" -gt 0 ]; then
    git -C "$repo" fetch --quiet --no-tags origin "${prefix}${last}:${prefix}${last}" \
        || die "the previous release tag broker-release/$last can't be fetched, or it differs from the local one"
    previous=$(git -C "$repo" rev-parse --verify "${prefix}${last}^{commit}")
    if [ "$allow_older" = false ] && ! git -C "$repo" merge-base --is-ancestor "$previous" "$commit"; then
        die "release $last has commits that $commit lacks; use --allow-older to go back"
    fi
fi

seq=$((last + 1))
tag="broker-release/$seq"
if git -C "$repo" show-ref --verify --quiet "refs/tags/$tag"; then
    die "$tag exists here but not on origin; delete it with: git tag -d $tag"
fi

message=$(jq -cnS --argjson seq "$seq" --arg commit "$commit" --arg hosts "$hosts" --argjson older "$allow_older" \
    '{seq: $seq, commit: $commit, hosts: ($hosts / "\n"), allow_older: $older}')
echo "$tag: $(git -C "$repo" log -1 --format='%h %s' "$commit")"
echo "$message"

git -C "$repo" -c gpg.format=ssh -c user.signingKey="$key" tag --sign --cleanup=verbatim --file=- "$tag" "$commit" \
    <<< "$message"
pushed=0
drop_unpushed() {
    [ "$pushed" -eq 1 ] || git -C "$repo" tag -d "$tag" > /dev/null
}
trap drop_unpushed EXIT
git -C "$repo" -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$signers" verify-tag "$tag" \
    || die "the signature is not by a key in common/release-signers, so nothing was pushed"
git -C "$repo" push --quiet origin "refs/tags/$tag:refs/tags/$tag" || die "origin refused $tag"
pushed=1
echo "pushed $tag"
