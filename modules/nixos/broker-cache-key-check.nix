{
  hosts,
  lib,
  pkgs,
}:
let
  cache = "broker-deploy";
  attic = "https://minz-attic-0.internal";
  keyOf = letter: "${cache}:${lib.concatStrings (lib.replicate 42 letter)}A=";

  renderedBy = host: host.config.environment.etc."nix/nix.conf".source or null;
  textsOf =
    host:
    let
      c = host.config;
    in
    builtins.unsafeDiscardStringContext (
      builtins.toJSON {
        inherit (c.nix) extraOptions settings;
        services = lib.mapAttrs (_: s: s.environment.NIX_CONFIG or null) c.systemd.services;
        users = lib.mapAttrs (_: u: { inherit (u.nix) extraOptions settings; }) (
          c.home-manager.users or { }
        );
        variables = c.environment.variables.NIX_CONFIG or null;
      }
    );

  markers = {
    trusted-public-keys = keyOf "a";
    extra-trusted-public-keys = keyOf "b";
    substituters = "${attic}/${cache}?priority=1";
    extra-substituters = "https://10.10.0.12/${cache}?priority=2";
    trusted-substituters = "${attic}/${cache}/";
    extraOptions = keyOf "c";
  };
  hidden = {
    service = "${attic}/${cache}?priority=3";
    variable = keyOf "d";
    user = keyOf "e";
  };
  plantedHost = hosts.minz-unifi-0.extendModules {
    modules = [
      {
        nix.settings = lib.mapAttrs (_: value: lib.mkForce [ value ]) (
          removeAttrs markers [ "extraOptions" ]
        );
        nix.extraOptions = "extra-trusted-public-keys = ${markers.extraOptions}";
        systemd.services.nix-daemon.environment.NIX_CONFIG = "extra-substituters = ${hidden.service}";
        environment.variables.NIX_CONFIG = "extra-trusted-public-keys = ${hidden.variable}";
      }
    ];
  };
  plantedUser = hosts.minz-desktop.extendModules {
    modules = [ { home-manager.users.minz1.nix.settings.trusted-public-keys = [ hidden.user ]; } ];
  };
  missing = host: lib.filter (value: !lib.hasInfix value (textsOf host));
  unnoticed =
    missing plantedHost (
      lib.attrValues markers
      ++ [
        hidden.service
        hidden.variable
      ]
    )
    ++ missing plantedUser [ hidden.user ];
in
assert lib.all (lib.hasInfix cache) (lib.attrValues markers ++ lib.attrValues hidden);
lib.throwIf (unnoticed != [ ])
  "broker-cache-key: planted settings went unnoticed: ${lib.concatStringsSep ", " unnoticed}"
  (
    pkgs.runCommand "broker-cache-key"
      {
        texts = lib.mapAttrs (_: textsOf) hosts;
        rendered = lib.mapAttrs (_: file: "${file}") (
          lib.filterAttrs (_: file: file != null) (lib.mapAttrs (_: renderedBy) hosts)
        );
        planted = "${renderedBy plantedHost}";
        markers = lib.attrValues markers;
        engine = pkgs.deploy-txn.src;
        key = keyOf "a";
        versionedKey = "${cache}-1:${lib.concatStrings (lib.replicate 42 "b")}A=";
        __structuredAttrs = true;
      }
      ''
        fail() {
          echo "broker-cache-key: $*" >&2
          exit 1
        }
        trusts() {
          grep -F ${cache} "$1"
        }
        names_key() {
          grep -rnE --include='*.go' --exclude='*_test.go' '${cache}(-[A-Za-z0-9._-]+)?:[A-Za-z0-9+/]{43}=' "$1"
        }
        refuse() {
          local message=$1 rc=0
          shift
          "$@" > /dev/null && rc=0 || rc=$?
          case "$rc" in
            1) ;;
            0) fail "$message" ;;
            *) fail "check errored (exit $rc): $message" ;;
          esac
        }

        [ "''${#texts[@]}" -eq ${toString (lib.length (lib.attrNames hosts))} ]
        [ "''${#rendered[@]}" -eq "''${#texts[@]}" ]
        for host in "''${!texts[@]}"; do
          printf '%s\n' "''${texts[$host]}" > settings
          refuse "$host trusts the cache ${cache} in its settings" trusts settings
          refuse "$host trusts the cache ${cache} in nix.conf" trusts "''${rendered[$host]}"
        done
        refuse "deploy-txn names the key of the cache ${cache}" names_key "$engine"

        [ "''${#markers[@]}" -eq ${toString (lib.length (lib.attrNames markers))} ]
        trusts "$planted" > found || fail "a planted nix.conf went unnoticed"
        for marker in "''${markers[@]}"; do
          grep -qF -- "$marker" found || fail "a planted setting went unnoticed in nix.conf: $marker"
        done
        mkdir sources versioned
        printf 'const trusted = "%s"\n' "$key" > sources/trust.go
        names_key sources > /dev/null || fail "a planted key in deploy-txn went unnoticed"
        printf 'const trusted = "%s"\n' "$versionedKey" > versioned/trust.go
        names_key versioned > /dev/null || fail "a planted versioned key in deploy-txn went unnoticed"
        touch "$out"
      ''
  )
