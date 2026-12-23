#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "usage: commit-msg-check <file>" >&2
    exit 2
fi

raw=$(cat "$1")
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

errors=()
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
    for err in "${errors[@]}"; do
        printf 'commit-msg-check: %s\n' "$err" >&2
    done
    exit 1
fi
