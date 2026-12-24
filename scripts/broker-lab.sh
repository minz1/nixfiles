#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: broker-lab scan [DIR] | run PART | phase N | all | verify N | debug PART | fixtures" >&2
    exit 2
}

die() {
    echo "broker-lab: $*" >&2
    exit 1
}

work=
cleanup() {
    [ -z "$work" ] || rm -rf "$work"
    work=
}
trap cleanup EXIT

repo_root() {
    git rev-parse --show-toplevel
}

search() {
    local root=$1 list=$2 files i rc
    shift 2
    mapfile -d '' -t files < "$list"
    for ((i = 0; i < ${#files[@]}; i += 500)); do
        rc=0
        (cd "$root" && grep -aHon "$@" -- "${files[@]:i:500}") || rc=$?
        [ "$rc" -le 1 ] || die "could not search every file in ${root}"
    done
}

list_files() {
    local root=$1
    shift
    (cd "$root" && find . -mindepth 1 \
        \( -path ./.git -o -path ./lab -o -type d -exec test -e '{}/.git' \; "$@" \) -prune \
        -o -type f -print0)
}

scan() {
    local root=$1 keys paths
    [ -d "$root" ] || die "${root} is not a directory"
    [ -s "$LAB_MARKS" ] || die "the list of lab keys is empty"
    work=$(mktemp -d)
    list_files "$root" > "$work/all"
    list_files "$root" -o -path ./docs -o -path ./.autopilot -o -name .terraform \
        -o -path ./flake.nix -o -path ./just/lab.just -o -path ./scripts/broker-lab.sh > "$work/code"
    [ -s "$work/all" ] || die "${root} has no files"
    keys=$(search "$root" "$work/all" -Ff "$LAB_MARKS")
    paths=$(search "$root" "$work/code" -E '(^|[^[:alnum:]_.-])lab/|/lab($|[^[:alnum:]_.-])')
    cleanup
    if [ -n "$keys" ]; then
        printf 'Lab identity outside the lab:\n%s\n' "$keys" >&2
    fi
    if [ -n "$paths" ]; then
        printf 'Reference to the lab directory:\n%s\n' "$paths" >&2
    fi
    [ -z "$keys$paths" ] || return 1
    echo "No lab identities or lab paths in ${root}."
}

lab_attr() {
    printf '%s#legacyPackages.x86_64-linux.brokerLab.%s' "$repo" "$1"
}

part_attr() {
    [[ $1 =~ ^[0-9]-[a-z0-9-]+$ ]] || die "not a part name: $1"
    lab_attr "parts.\"$1\""
}

parts_of() {
    local listed
    listed=$(nix eval --json "$(lab_attr phases)")
    if [ "$1" = all ]; then
        jq -r '[.[][]] | unique[]' <<< "$listed"
    else
        jq -er --arg phase "$1" '.[$phase] // empty | .[]' <<< "$listed" || die "phase $1 has no parts"
    fi
}

preflight() {
    local store=${LAB_STORE:-/nix/store} meminfo=${LAB_MEMINFO:-/proc/meminfo} disk memory
    disk=$(df --output=avail -B1G "$store" | tail -n 1)
    [ "$disk" -ge 25 ] || die "only ${disk} GB free in ${store}, the lab needs 25"
    memory=$(awk '$1 == "MemAvailable:" { print int($2 / 1048576) }' "$meminfo")
    [ "$memory" -ge 6 ] || die "only ${memory} GB of memory available, the lab needs 6"
    if pgrep -x deploy > /dev/null || pgrep -G nixbld > /dev/null; then
        echo "broker-lab: a build or deploy is running, timings will be off" >&2
    fi
}

run_parts() {
    local part attr
    scan "$repo"
    for part in "$@"; do
        preflight
        echo "==> ${part}"
        attr=$(part_attr "$part")
        nix build --no-link --print-build-logs "$attr"
    done
}

verify() {
    local part attr out listed missing=0
    listed=$(parts_of "$1")
    for part in $listed; do
        attr=$(part_attr "$part")
        out=$(nix eval --raw "${attr}.outPath")
        if nix path-info "$out" > /dev/null 2>&1; then
            echo "${part}: passed on this tree"
        else
            echo "${part}: no result for this tree" >&2
            missing=1
        fi
    done
    return "$missing"
}

debug() {
    local attr driver
    preflight
    attr=$(part_attr "$1")
    driver=$(nix build --no-link --print-out-paths "${attr}.driverInteractive")
    exec "$driver/bin/nixos-test-driver"
}

fixtures() {
    local attr
    work=$(mktemp -d)
    attr=$(lab_attr labctl)
    nix run "$attr" -- fixtures "$work/fixtures"
    install -m 0644 "$work/fixtures/identities.json" "$repo/lab/identities.json"
    cleanup
}

command=${1:-}
[ -n "$command" ] || usage
shift

case "$command" in
    scan)
        [ $# -le 1 ] || usage
        scan "${1:-$(repo_root)}"
        exit
        ;;
    run | phase | verify | debug) [ $# -eq 1 ] || usage ;;
    all | fixtures) [ $# -eq 0 ] || usage ;;
    *) usage ;;
esac

repo=$(repo_root)
case "$command" in
    run) run_parts "$1" ;;
    phase | all)
        listed=$(parts_of "${1:-all}")
        mapfile -t parts <<< "$listed"
        run_parts "${parts[@]}"
        ;;
    verify) verify "$1" ;;
    debug) debug "$1" ;;
    fixtures) fixtures ;;
esac
