set -euo pipefail

mode="${1:?usage: agent-guard push-wall|tests-note|secret-read}"
input="$(cat)"

if printf '%s' "$input" | jq -e 'has("toolCall")' > /dev/null; then
    cli=agy
else
    cli=claude
fi
cwd="$(printf '%s' "$input" | jq -r '.cwd // ""')"

allow() {
    if [ "$cli" = agy ]; then
        printf '{"decision":"allow"}\n'
    fi
    exit 0
}

deny() {
    if [ "$cli" = agy ]; then
        jq -nc --arg r "$1" '{decision:"deny",reason:$r}'
    else
        jq -nc --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
    fi
    exit 0
}

note() {
    if [ "$cli" = agy ]; then
        jq -nc --arg r "$1" '{decision:"allow",reason:$r}'
    else
        jq -nc --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$r}}'
    fi
    exit 0
}

push_wall() {
    local cmd seg segments idx n w repo_dir subcmd p ref dest only branch pushes_main pos_count i
    if [ "$cli" = agy ]; then
        cmd="$(printf '%s' "$input" | jq -r '.toolCall.args.CommandLine // ""')"
    else
        cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // ""')"
    fi
    case "$cmd" in
        *git*push*) ;;
        *) allow ;;
    esac

    segments="$(printf '%s\n' "$cmd" | awk '{gsub(/&&|\|\||[;|]/, "\n"); print}')"
    while IFS= read -r seg; do
        seg="${seg#"${seg%%[![:space:]]*}"}"
        [ -z "$seg" ] && continue
        local -a words=()
        read -r -a words <<< "$seg"
        idx=0
        n="${#words[@]}"
        while [ "$idx" -lt "$n" ]; do
            case "${words[$idx]}" in
                *=* | env | command | builtin | nohup | nice | timeout) idx=$((idx + 1)) ;;
                *) break ;;
            esac
        done
        if [ "$idx" -ge "$n" ] || [ "${words[$idx]}" != git ]; then
            continue
        fi
        idx=$((idx + 1))

        repo_dir="$cwd"
        subcmd=""
        while [ "$idx" -lt "$n" ]; do
            w="${words[$idx]}"
            case "$w" in
                -C)
                    if [ $((idx + 1)) -lt "$n" ]; then
                        repo_dir="${words[$((idx + 1))]}"
                    fi
                    idx=$((idx + 2))
                    ;;
                -c | --git-dir | --work-tree | --namespace) idx=$((idx + 2)) ;;
                -*) idx=$((idx + 1)) ;;
                *)
                    subcmd="$w"
                    idx=$((idx + 1))
                    break
                    ;;
            esac
        done
        [ "$subcmd" != push ] && continue

        local -a positionals=()
        while [ "$idx" -lt "$n" ]; do
            w="${words[$idx]}"
            case "$w" in
                --force | -f | --force-with-lease | --force-with-lease=* | --force-if-includes)
                    deny "Blocked force-push to protect pushed git history."
                    ;;
                -[a-zA-Z]*f*)
                    deny "Blocked force-push (-f) to protect pushed git history."
                    ;;
                -o | --push-option | --repo | --receive-pack | --exec) idx=$((idx + 2)) ;;
                --)
                    idx=$((idx + 1))
                    while [ "$idx" -lt "$n" ]; do
                        positionals+=("${words[$idx]}")
                        idx=$((idx + 1))
                    done
                    ;;
                -*) idx=$((idx + 1)) ;;
                *)
                    positionals+=("$w")
                    idx=$((idx + 1))
                    ;;
            esac
        done

        for p in "${positionals[@]}"; do
            case "$p" in
                +*) deny "Blocked force-push (+refspec) to protect pushed git history." ;;
            esac
        done

        pushes_main=0
        pos_count="${#positionals[@]}"
        if [ "$pos_count" -ge 2 ]; then
            for ((i = 1; i < pos_count; i++)); do
                ref="${positionals[$i]}"
                dest="$ref"
                case "$ref" in
                    *:*) dest="${ref#*:}" ;;
                esac
                dest="${dest#refs/heads/}"
                if [ "$dest" = main ] || [ "$dest" = master ]; then
                    pushes_main=1
                fi
            done
        else
            if [ "$pos_count" -eq 1 ]; then
                only="${positionals[0]}"
                if [ "$only" = main ] || [ "$only" = master ]; then
                    pushes_main=1
                fi
            fi
            if [ "$pushes_main" -eq 0 ] && [ -n "$repo_dir" ] && [ -d "$repo_dir" ]; then
                branch="$(git -C "$repo_dir" symbolic-ref --short HEAD 2> /dev/null || true)"
                if [ "$branch" = main ] || [ "$branch" = master ]; then
                    pushes_main=1
                fi
            fi
        fi
        if [ "$pushes_main" -eq 1 ]; then
            deny "Direct push to main/master needs owner confirmation; leave it for the owner."
        fi
    done <<< "$segments"
    allow
}

tests_note() {
    local target full base dir
    if [ "$cli" = agy ]; then
        target="$(printf '%s' "$input" | jq -r '.toolCall.args.Path // .toolCall.args.TargetFile // ""')"
    else
        target="$(printf '%s' "$input" | jq -r '.tool_input.file_path // .tool_input.notebook_path // ""')"
    fi
    [ -z "$target" ] && allow
    full="$target"
    if [ "${target#/}" = "$target" ] && [ -n "$cwd" ]; then
        full="${cwd%/}/$target"
    fi
    base="$(basename "$full")"
    if ! printf '%s' "$full" | grep -Eq '(^|/)(tests?|__tests__|spec)/' \
        && ! printf '%s' "$base" | grep -Eq '(_test\.|\.test\.|\.spec\.|^test_)'; then
        allow
    fi
    dir="$(dirname "$full")"
    if [ -d "$dir" ] && git -C "$dir" ls-files --error-unmatch -- "$full" > /dev/null 2>&1; then
        note "Editing existing tracked test file $target: call-site, rename and fixture updates are fine; never remove or loosen an existing assertion unless a dated owner-approved Live Note covers it."
    fi
    allow
}

secret_read() {
    local paths p full
    if [ "$cli" = agy ]; then
        paths="$(printf '%s' "$input" | jq -r '[.toolCall.args | .. | strings] | .[]')"
    else
        paths="$(printf '%s' "$input" | jq -r '[.tool_input | .. | strings] | .[]')"
    fi
    while IFS= read -r p; do
        [ -z "$p" ] && continue
        full="$p"
        if [ "${p#/}" = "$p" ] && [ -n "$cwd" ]; then
            full="${cwd%/}/$p"
        fi
        if printf '%s' "$full" | grep -Eq '(^|/)\.env$|(^|/)secrets(/|$)'; then
            deny "Reading .env files and secrets/ is denied."
        fi
    done <<< "$paths"
    allow
}

case "$mode" in
    push-wall) push_wall ;;
    tests-note) tests_note ;;
    secret-read) secret_read ;;
    *)
        echo "unknown mode: $mode" >&2
        exit 2
        ;;
esac
