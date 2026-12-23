#!/usr/bin/env bash
set -euo pipefail

outputs=0
if [ "${1:-}" = --outputs ]; then
    outputs=1
    shift
fi

repo=$(git rev-parse --show-toplevel)
before="${1:-}"
after=$(git -C "$repo" rev-parse --verify "${2:-HEAD}^{commit}")
all=$(fleet hosts | xargs)

branch="${CI_BRANCH:-main}"
runs_url="${CI_LAST_SUCCESS_URL:-}"
if [ -z "$runs_url" ] && [ "${GITHUB_EVENT_NAME:-}" = push ] \
    && [ -n "${GITHUB_API_URL:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
    encoded_ref=$(jq -nr --arg ref "refs/heads/${branch}" '$ref | @uri')
    runs_url="${GITHUB_API_URL}/repos/${GITHUB_REPOSITORY}/actions/runs?workflow_id=build.yaml&event=push&status=success&ref=${encoded_ref}&limit=50"
fi

fetch_runs() {
    local args=(-fsS --connect-timeout 5 --max-time 20)
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        printf 'Authorization: token %s\n' "$GITHUB_TOKEN" | curl "${args[@]}" -H @- "$runs_url"
    else
        curl "${args[@]}" "$runs_url"
    fi
}

last_success() {
    fetch_runs | jq -r --arg branch "$branch" --arg after "$after" '
        [.workflow_runs[]
            | select(.workflow_id == "build.yaml" and .event == "push"
                and .prettyref == $branch and .status == "success"
                and .commit_sha != $after)]
        | sort_by(-(.id // 0)) | .[0].commit_sha // empty'
}

resolve_base() {
    local candidate="" commit
    if [ -n "$runs_url" ] || [ "${GITHUB_EVENT_NAME:-}" = push ]; then
        if [ -z "$runs_url" ]; then
            echo "push event without Forgejo API context; building every host" >&2
            return 0
        fi
        if ! candidate=$(last_success); then
            echo "could not read past workflow runs; building every host" >&2
            return 0
        elif [ -z "$candidate" ]; then
            echo "no earlier successful build found; building every host" >&2
            return 0
        fi
    else
        candidate="$before"
    fi
    if ! commit=$(git -C "$repo" rev-parse --verify --quiet "${candidate}^{commit}"); then
        echo "base '${candidate}' is not a commit in this checkout; building every host" >&2
    elif ! git -C "$repo" merge-base --is-ancestor "$commit" "$after"; then
        echo "base ${commit} is not an ancestor of ${after}; building every host" >&2
    else
        echo "$commit"
    fi
}

drvs() {
    nix eval --json "git+file://${repo}?rev=$1#nixosConfigurations" \
        --apply 'cs: builtins.mapAttrs (_: c: c.config.system.build.toplevel.drvPath) cs'
}

base=$(resolve_base)
hosts=$all
if [ -n "$base" ]; then
    head_drvs=$(drvs "$after")
    if base_drvs=$(drvs "$base"); then
        hosts=$(jq -nr --argjson b "$base_drvs" --argjson h "$head_drvs" --arg all "$all" \
            '$all | split(" ") | map(select($h[.] != $b[.])) | join(" ")')
    else
        echo "base eval failed at ${base}; building every host" >&2
    fi
fi

if [ "$outputs" -eq 1 ]; then
    printf 'base=%s\nhosts=%s\n' "$base" "$hosts"
else
    echo "$hosts"
fi
