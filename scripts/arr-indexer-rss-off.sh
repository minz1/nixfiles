#!/usr/bin/env bash
set -euo pipefail

app=$1
name=$2
tries=60

say() {
    echo "arr-indexer-rss-off: $app $name: $1"
}

until indexers=$(media-api "$app" GET indexer 2> /dev/null); do
    tries=$((tries - 1))
    if [ "$tries" -le 0 ]; then
        say "indexer list unavailable" >&2
        exit 1
    fi
    sleep 5
done

matches=$(jq -c --arg name "$name (Prowlarr)" 'map(select(.name == $name))' <<< "$indexers")
if [ "$matches" = "[]" ]; then
    say "not present"
    exit 0
fi

body=$(jq -c '{ids: map(select(.enableRss) | .id), enableRss: false}' <<< "$matches")
if jq -e '.ids == []' <<< "$body" > /dev/null; then
    say "RSS already off"
    exit 0
fi

saved=$(media-api "$app" PUT indexer/bulk "$body" --write)
if ! jq -e 'length > 0 and all(.[]; .enableRss == false)' <<< "$saved" > /dev/null; then
    say "RSS change was not kept" >&2
    exit 1
fi
say "RSS turned off"
