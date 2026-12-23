#!/usr/bin/env bash
set -euo pipefail

check_message() {
    local label="$1"
    local raw="$2"
    local cleaned subject line
    local errors=()

    cleaned=""
    while IFS= read -r line; do
        if [[ "$line" == "# ------------------------ >8 ------------------------" ]]; then
            break
        fi
        [[ "$line" == \#* ]] && continue
        cleaned+="${line}"$'\n'
    done <<< "$raw"

    subject=""
    while IFS= read -r line; do
        if [[ -n "$line" ]]; then
            subject="$line"
            break
        fi
    done <<< "$cleaned"

    if [[ -z "$subject" ]]; then
        errors+=("empty commit message")
    elif [[ ! "$subject" =~ ^(Merge\ |Revert\ \"|[a-z0-9][a-z0-9._/-]*:\ [^[:space:]].*$) ]]; then
        errors+=("subject must follow '<scope>: <concrete change>' without parenthesized qualifiers: $subject")
    fi

    if printf '%s' "$cleaned" | grep -qiE '(^|[^[:alnum:]_-])(ops|sec|host|media|net|bak|res|ci|ar|infra)-[1-9][0-9]*($|[^[:alnum:]_-])'; then
        errors+=("contains internal roadmap identifier (e.g. OPS-n, SEC-n, HOST-n)")
    fi

    if printf '%s' "$cleaned" | grep -qiE '(^|[^[:alnum:]_])(wave|batch|phase|rounds?|cluster|slice|section|milestone|plan)[[:space:]-]+[0-9]+[a-z]?($|[^[:alnum:]_])'; then
        errors+=("contains internal plan/wave/batch/phase/round/cluster identifier")
    fi

    if printf '%s' "$cleaned" | grep -qiE '\([[:space:]]*(8[a-d]|s[0-9]+)([[:space:],;].*)?\)'; then
        errors+=("contains internal section code in parentheses")
    fi

    if printf '%s' "$cleaned" | grep -qiE '^[[:space:]]*Co-Authored-By:'; then
        errors+=("contains forbidden Co-Authored-By trailer")
    fi

    if ((${#errors[@]} > 0)); then
        local err
        for err in "${errors[@]}"; do
            printf 'commit-msg-check: %s: %s\n' "$label" "$err" >&2
        done
        return 1
    fi
}

if [[ "${1:-}" == "--range" ]]; then
    shift
    use_merge_base=0
    if [[ "${1:-}" == "--merge-base" ]]; then
        use_merge_base=1
        shift
    fi
    before="${1:-HEAD~1}"
    after="${2:-HEAD}"
    if [[ "${3:-}" == "--merge-base" ]]; then
        use_merge_base=1
    fi
    zero_sha="0000000000000000000000000000000000000000"
    repo=$(git rev-parse --show-toplevel)
    head=$(git -C "$repo" rev-parse --verify --quiet "${after}^{commit}")
    base=""
    if [[ -n "$before" && "$before" != "$zero_sha" ]]; then
        if resolved=$(git -C "$repo" rev-parse --verify --quiet "${before}^{commit}"); then
            if ((use_merge_base == 1)); then
                base=$(git -C "$repo" merge-base "$resolved" "$head" 2> /dev/null || printf '%s' "$resolved")
            else
                base="$resolved"
            fi
        fi
    fi
    if [[ -n "$base" ]]; then
        revspec="${base}..${head}"
    else
        revspec="${head}^..${head}"
    fi
    failed=0
    while IFS= read -r sha; do
        [[ -n "$sha" ]] || continue
        msg=$(git -C "$repo" log -1 --format=%B "$sha")
        if ! check_message "${sha:0:7}" "$msg"; then
            failed=1
        fi
    done < <(git -C "$repo" rev-list --no-merges "$revspec")
    exit "$failed"
fi

if [[ $# -ne 1 ]]; then
    echo "usage: commit-msg-check <file> | commit-msg-check --range [--merge-base] <before> <after>" >&2
    exit 2
fi

check_message "$1" "$(cat "$1")"
