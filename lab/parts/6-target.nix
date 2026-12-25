{
  fixtures,
  identities,
  labTest,
  labTopology,
  lib,
  pkgs,
  roles,
}:
{
  name,
  others ? { },
  known ? { },
  globalTimeout ? 900,
}:
let
  inherit (labTopology) addresses hosts;
  release = "26.05.20260101.abcdef0";
  target = "minz-unifi-0";
  attic = "minz-attic-0";

  tokenKey = pkgs.runCommand "lab-attic-token-key" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    openssl genrsa -traditional 2048 | base64 -w0 > $out
  '';

  hold = marker: action: ''
    if [ -e /run/lab-hold/${marker}-${action} ]; then
      touch /run/lab-hold/${marker}-${action}.reached
      while [ -e /run/lab-hold/${marker}-${action} ]; do sleep 0.1; done
    fi
  '';
  marked = set: marker: {
    environment.etc."lab-marker".text = set marker;
    system.preSwitchChecks.labHold = set ''
      echo "${marker} $2" >> /run/lab-switches
      hold="/run/lab-hold/${marker}-$2"
      if [ -e "$hold" ]; then
        touch "$hold.reached"
        while [ -e "$hold" ]; do sleep 0.1; done
      fi
    '';
  };

  next = {
    one = {
      imports = [ (marked lib.mkForce "one") ];
      environment.etc."lab-leaf".source = pkgs.writeText "lab-leaf" "honest\n";
      environment.etc."lab-blob".source = pkgs.runCommand "lab-blob" { } "head -c 64M /dev/zero > $out";
      systemd.services.lab-late = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStartSec = "infinity";
        };
        script = hold "one" "started";
      };
      boot.loader.systemd-boot.extraInstallCommands = ''
        export PATH=${pkgs.coreutils}/bin
        ${hold "one" "installed"}
      '';
    };
    bare = {
      imports = [ (marked lib.mkForce "bare") ];
      homelab.brokerTarget.publisherKeys = lib.mkForce [ ];
    };
  };

  closureOf =
    toplevel:
    pkgs.runCommand "lab-closure.json"
      {
        nativeBuildInputs = [
          pkgs.jq
          pkgs.nix
        ];
        __structuredAttrs = true;
        exportReferencesGraph.closure = [ toplevel ];
      }
      ''
        jq -r '.closure[].narHash' "$NIX_ATTRS_JSON_FILE" \
          | NIX_STATE_DIR=$PWD xargs nix-hash --type sha256 --to-sri > hashes
        jq --rawfile hashes hashes '($hashes / "\n") as $sri | [ .closure | to_entries[] | {
          path: .value.path,
          nar_sha256: $sri[.key],
          nar_size: .value.narSize,
          references: (.value.references | sort),
          origin: "built"
        } ] | sort_by(.path)' "$NIX_ATTRS_JSON_FILE" > "$out"
      '';
in
labTest {
  inherit globalTimeout name;
  phase = 6;
  hosts = {
    ${attic} =
      { nodes, ... }:
      {
        lab.ownCertificate = true;
        lab.persistInMemory = true;
        lab.secretFiles.attic_jwt_secret = "${tokenKey}";
        virtualisation.memorySize = 1536;
        virtualisation.additionalPaths = lib.attrValues nodes.${target}.system.build.labNext;
        environment.systemPackages = [ pkgs.attic-client ];
      };
    ${target} =
      { extendModules, ... }:
      {
        imports = [ (marked lib.id "base") ];
        lab.bootable = true;
        lab.ownCertificate = true;
        virtualisation.memorySize = 1536;
        virtualisation.emptyDiskImages = lib.mkForce [ 4096 ];
        system.nixos.label = lib.mkOverride 40 release;
        environment.etc."lab-ballast".source = pkgs.writeText "lab-ballast" "ballast\n";
        system.build.labNext = lib.mapAttrs (
          _: module: (extendModules { modules = [ module ]; }).config.system.build.toplevel
        ) next;
      };
  };
  others = {
    stub = {
      imports = [ roles.stub ];
      systemd.network.networks."10-incus_bridge".address = [ "${hosts.broker}/24" ];
    };
  }
  // others;
  testScript =
    { nodes, ... }:
    let
      machine = nodes.${target};
      systems = machine.system.build.labNext // {
        base = machine.system.build.toplevel;
      };
      kernel = machine.boot.kernelPackages.kernel.modDirVersion;
    in
    lib.concatStringsSep "\n\n" [
      (builtins.readFile ./common.py)
      (builtins.readFile ./sshca.py)
      "LAB: dict[str, Any] = json.loads(${
        builtins.toJSON (
          builtins.toJSON (
            {
              inherit (hosts) broker unifi;
              inherit (addresses) gatewayMgmt;
              inherit kernel;
              checks = import ../../modules/lib/broker-required-checks.nix;
              closures = lib.mapAttrs (_: toplevel: "${closureOf toplevel}") systems;
              fixtures = "${fixtures}";
              publisher = identities.publishers.manifest.id;
              systems = lib.mapAttrs (_: toplevel: "${toplevel}") systems;
            }
            // known
          )
        )
      })"
      (builtins.readFile ./deploys.py)
      (builtins.readFile (./. + "/${name}.py"))
    ];
}
