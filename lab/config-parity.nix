{ pkgs }:
configs:
pkgs.runCommand "broker-lab-config-parity"
  {
    nativeBuildInputs = [ pkgs.jq ];
    inherit configs;
    __structuredAttrs = true;
  }
  ''
    fail() {
      echo "broker-lab-config-parity: $*" >&2
      exit 1
    }
    judge() {
      jq -nr --arg name "$1" --slurpfile production "$2" --slurpfile lab "$3" --argjson allowed "$4" \
        -f ${./config-parity.jq}
    }
    silent() {
      local said
      said=$(judge "$@") || fail "can't compare $2 with $3"
      [ -z "$said" ] || fail "the lab isn't production:"$'\n'"$said"
    }
    noticed() {
      local said want count=$1
      said=$(judge planted "$2" "$3" "$4") || fail "can't compare a planted configuration"
      shift 4
      [ "$(wc -l <<< "$said")" -eq "$count" ] || fail "want $count planted differences, got:"$'\n'"$said"
      for want in "$@"; do
        grep -qF -- "planted: brokerConfig.$want" <<< "$said" || fail "planted difference went unnoticed: $want"
      done
    }

    mapfile -t pairs < <(jq -c '.configs[]' "$NIX_ATTRS_JSON_FILE")
    [ "''${#pairs[@]}" -gt 0 ] || fail "there is nothing to compare"
    for pair in "''${pairs[@]}"; do
      name=$(jq -r .name <<< "$pair")
      production=$(jq -r .production <<< "$pair")
      lab=$(jq -r .lab <<< "$pair")
      allowed=$(jq -c .allowed <<< "$pair")

      silent "$name" "$production" "$production" '[]'
      change='del(.ntfy) | .api_listener = true | .oidc.subject = "planted" | .state_dir = "/planted"
        | .ui_tls.issuer_organization = "planted"'
      planted=(
        "api_listener (lab) differs"
        "ntfy (production) differs"
        "oidc.subject (both) differs"
        "state_dir (both) differs"
        "ui_tls.issuer_organization (both) differs"
      )
      jq "$change" "$production" > changed-production.json
      jq "$change" "$lab" > changed-lab.json
      noticed 5 "$production" changed-production.json '[]' "''${planted[@]}"
      noticed 5 "$production" changed-lab.json "$allowed" "''${planted[@]}"

      mapfile -t stale < <(jq -r '.[] | "\(.path[1:] | join(".")) (\(.side)) is on the list"' <<< "$allowed")
      [ "''${#stale[@]}" -gt 0 ] || fail "no allowed differences for $name"
      noticed "''${#stale[@]}" "$production" "$production" "$allowed" "''${stale[@]}"

      : > empty.json
      echo '{' > broken.json
      echo '[]' > list.json
      cat "$production" "$production" > twice.json
      for bad in missing.json empty.json broken.json list.json twice.json; do
        if judge planted "$production" "$bad" '[]' > /dev/null 2>&1; then
          fail "the unusable configuration $bad was accepted"
        fi
      done

      silent "$name" "$production" "$lab" "$allowed"
    done
    touch "$out"
  ''
