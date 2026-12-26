{
  broker-lab,
  hostModules,
  hostSpecialArgs,
  labctl,
  lib,
  nixosConfigurations,
  pkgs,
  programs,
  source,
  topology,
}:
let
  rollout = import ../common/broker-rollout.nix;
  passkeysFile = ../common/broker-passkeys.nix;

  identities = import ./identities.nix { inherit lib; };
  labTopology = import ./topology.nix { inherit lib topology; };
  fixtures = import ./fixtures.nix { inherit identities labctl pkgs; };
  ageKeys = import ./age-keys.nix { inherit identities lib pkgs; };
  phaseSwitches = import ./phases.nix {
    inherit
      fixtures
      identities
      lib
      topology
      ;
  };
  allowedDifferences = import ./allowed.nix;
  parity = import ./parity.nix {
    inherit (failClosed) configOf;
    inherit lib;
  };
  configParity = import ./config-parity.nix { inherit pkgs; };
  authorities = import ./authorities.nix { inherit lib; };
  isolation = import ./isolation.nix { inherit authorities lib; };
  failClosed = import ./fail-closed.nix {
    inherit
      authorities
      lib
      pkgs
      topology
      ;
  };
  dummySecret = "lab-dummy-0123456789abcdef0123456789";
  roles = import ./nodes.nix {
    brokerConfig = failClosed.configOf nixosConfigurations.${failClosed.brokerHost};
    inherit
      labctl
      dummySecret
      labTopology
      lib
      pkgs
      ;
  };
  overrides = import ./overrides.nix {
    inherit (failClosed) brokerHost configOf;
    inherit
      ageKeys
      dummySecret
      fixtures
      identities
      labTopology
      ;
  };

  perHost = [
    "endpoints"
    "hostName"
    "node"
  ];

  hostNode = phase: host: extra: {
    imports = hostModules host ++ [
      { _module.args = lib.getAttrs perHost (hostSpecialArgs host); }
      (phaseSwitches phase host)
      overrides
      extra
    ];
  };

  bareTarget = phase: host: {
    imports =
      lib.filter (m: !(lib.isPath m && m == ../hosts + "/${host}/configuration.nix")) (hostModules host)
      ++ [
        {
          _module.args = lib.getAttrs perHost (hostSpecialArgs host);
          system.stateVersion = "25.11";
          virtualisation.memorySize = 512;
        }
        (phaseSwitches phase host)
        overrides
      ];
  };

  labTest =
    {
      name,
      phase,
      hosts,
      others ? { },
      partly ? [ ],
      standIns ? { },
      globalTimeout ? 240,
      testScript,
    }:
    let
      base = pkgs.testers.runNixOSTest {
        name = "broker-lab-${name}";
        node.pkgsReadOnly = false;
        node.specialArgs = removeAttrs (hostSpecialArgs (lib.head (lib.attrNames hosts))) perHost;
        nodes = lib.mapAttrs (host: extra: hostNode phase host extra) hosts // others;
        inherit globalTimeout testScript;
      };
      compared = map (host: {
        name = host;
        production = productionAt phase host;
        lab = test.nodes.${host};
        allowed = allowedDifferences phase host ++ standIns.${host} or [ ];
      }) (lib.attrNames hosts);
      differences =
        lib.concatMap parity.compare compared
        ++ lib.concatMap (
          host:
          parity.comparePartly {
            name = host;
            production = productionAt phase host;
            lab = test.nodes.${host};
          }
        ) partly;
      configs = lib.concatMap parity.configs compared;
      sameConfigs = configParity configs;
      test =
        if hosts ? ${failClosed.brokerHost} then
          base.overrideTestDerivation { inherit sameConfigs; }
        else
          base;
    in
    {
      inherit differences sameConfigs;
      checked =
        if differences == [ ] then
          test
        else
          throw "broker-lab ${name}: the lab isn't production:\n${lib.concatStringsSep "\n" differences}";
    };

  productionAt =
    phase: host:
    (nixosConfigurations.${host}.extendModules { modules = [ (phaseSwitches phase host) ]; }).config;

  parityHosts = [
    "minz-broker-0"
    "minz-obs-0"
    "minz-pki-0"
    "minz-unifi-0"
  ];
  fleet = labTest {
    name = "fleet";
    phase = 7;
    hosts = lib.genAttrs parityHosts (_: { });
    testScript = "";
  };

  twoNet =
    phase:
    import ./parts/2-net.nix {
      inherit
        dummySecret
        fixtures
        labTest
        labTopology
        lib
        phase
        pkgs
        roles
        ;
    };

  fourObs =
    phase:
    import ./parts/4-obs.nix {
      inherit
        labctl
        dummySecret
        fixtures
        identities
        labTest
        labTopology
        lib
        phase
        pkgs
        roles
        ;
    };

  onTarget = import ./parts/6-target.nix {
    inherit
      fixtures
      identities
      labTest
      labTopology
      lib
      pkgs
      roles
      ;
  };

  tests = {
    "0-smoke" = import ./parts/0-smoke.nix {
      inherit
        labctl
        fixtures
        identities
        labTest
        labTopology
        lib
        pkgs
        roles
        ;
    };
    "2-app" = import ./parts/2-app.nix {
      inherit
        fixtures
        labTest
        labTopology
        lib
        pkgs
        roles
        ;
    };
    "2-net" = twoNet 2;
    "2-net-phase3" = twoNet 3;
    "3-api" = import ./parts/3-api.nix {
      inherit
        fixtures
        labTest
        labTopology
        lib
        pkgs
        roles
        ;
    };
    "3-foreign" = import ./parts/3-foreign.nix {
      inherit
        fixtures
        labTest
        labTopology
        lib
        pkgs
        roles
        ;
    };
    "4-ca" = import ./parts/4-ca.nix {
      inherit
        labctl
        fixtures
        labTest
        labTopology
        lib
        pkgs
        roles
        ;
    };
    "4-obs" = fourObs 4;
    "4-obs-phase6" = fourObs 6;
    "4-recovery" = import ./parts/4-recovery.nix {
      inherit
        labctl
        bareTarget
        dummySecret
        fixtures
        identities
        labTest
        labTopology
        lib
        pkgs
        roles
        ;
    };
    "5-units" = import ./parts/5-units.nix {
      inherit
        labctl
        fixtures
        identities
        labTest
        labTopology
        lib
        pkgs
        roles
        ;
    };
    "6-verify" = onTarget { name = "6-verify"; };
    "6-lock" = onTarget {
      name = "6-lock";
      known = {
        hub = labTopology.addresses.edgeMgmt;
        gateway = labTopology.addresses.gatewayMgmt;
      };
      others = {
        vps = import ./parts/vps.nix {
          inherit identities pkgs roles;
          authorities = import ../modules/lib/ssh-authorities.nix { inherit lib; };
        };
        wan = roles.gateway;
      };
    };
    "6-publish" = import ./parts/6-publish.nix {
      inherit
        labctl
        fixtures
        identities
        labTest
        labTopology
        lib
        pkgs
        programs
        roles
        ;
    };
    "6-power-switch" = onTarget { name = "6-power-switch"; };
    "6-power-commit" = onTarget { name = "6-power-commit"; };
    "7-secrets" = import ./parts/7-secrets.nix {
      inherit
        ageKeys
        dummySecret
        fixtures
        identities
        labTest
        labTopology
        lib
        pkgs
        roles
        ;
    };
  };

  verdict =
    name: problems: ok:
    if problems == [ ] then ok else throw "${name}:\n${lib.concatStringsSep "\n" problems}";

  negatives = import ./negatives.nix {
    inherit
      authorities
      failClosed
      identities
      isolation
      lib
      nixosConfigurations
      parity
      phaseSwitches
      ;
  };

  settledFiles = {
    inherit rollout;
    passkeys = if builtins.pathExists passkeysFile then import passkeysFile else [ ];
    sopsPolicy = builtins.readFile ../scripts/sops_policy_check.py;
    sopsRules = builtins.readFile ../.sops.yaml;
    agentCa = builtins.pathExists ../hosts/minz-pki-0/broker_agent_ca.crt;
    releaseSigners = builtins.readFile ../common/release-signers;
  };
in
{
  checks = {
    inherit labctl;
    labctl-lint = labctl.tests.lint;
    labctl-race = labctl.tests.race;
    broker-lab-fixtures = fixtures;

    broker-fail-closed =
      verdict "broker-fail-closed"
        (
          failClosed.violations {
            inherit rollout;
            hosts = nixosConfigurations;
          }
          ++ failClosed.fileViolations settledFiles
          ++ negatives.failClosed
        )
        (
          failClosed.check {
            inherit rollout source;
            hosts = nixosConfigurations;
            planted = negatives.keyFiles;
          }
        );

    broker-lab-isolation =
      verdict "broker-lab-isolation" (isolation.violations nixosConfigurations ++ negatives.isolation)
        (
          pkgs.runCommand "broker-lab-isolation"
            {
              nativeBuildInputs = [ broker-lab ];
              material = lib.mapAttrs (_: isolation.material) nixosConfigurations;
              files = isolation.authorityFiles nixosConfigurations;
              planted = negatives.keyFiles;
              __structuredAttrs = true;
            }
            ''
              ${authorities.collect}
              mkdir -p evaluated/hosts
              for host in "''${!material[@]}"; do
                printf '%s\n' "''${material[$host]}" > "evaluated/hosts/$host.json"
              done
              collect evaluated/authorities "''${files[@]}"
              [ "$(ls evaluated/hosts | wc -l)" -eq ${toString (lib.length (lib.attrNames nixosConfigurations))} ]
              broker-lab scan evaluated
              broker-lab scan ${source}

              noticed() {
                if broker-lab scan "$1" 2> said || ! grep -q "^Lab identity outside the lab" said; then
                  cat said >&2
                  echo "a lab key went unnoticed: $2" >&2
                  exit 1
                fi
              }
              mkdir planted
              printf '%s\n' ${lib.escapeShellArg negatives.labMaterial} > planted/host.json
              noticed planted "on a host"
              [ "''${#planted[@]}" -gt 0 ]
              for file in "''${planted[@]}"; do
                rm -rf one
                collect one "$file"
                noticed one "$file"
              done

              mkdir a b
              echo first > a/root.crt
              echo second > b/root.crt
              chmod a-w a/root.crt b/root.crt
              collect twins a/root.crt b/root.crt
              grep -qx first twins/0-root.crt
              grep -qx second twins/1-root.crt
              touch "$out"
            ''
        );

    broker-lab-parity = verdict "broker-lab-parity" (fleet.differences ++ negatives.parity) (
      pkgs.runCommand "broker-lab-parity" { inherit (fleet) sameConfigs; } "touch $out"
    );
  };

  brokerLab = {
    inherit fixtures labctl;
    parts = lib.mapAttrs (_: t: t.checked) tests;
    phases = {
      "0" = [ "0-smoke" ];
      "2" = [
        "2-app"
        "2-net"
      ];
      "3" = [
        "3-api"
        "3-foreign"
        "2-net-phase3"
      ];
      "4" = [
        "4-ca"
        "4-obs"
        "4-recovery"
      ];
      "5" = [ "5-units" ];
      "6" = [
        "6-verify"
        "6-lock"
        "6-publish"
        "6-power-switch"
        "6-power-commit"
        "4-obs-phase6"
      ];
      "7" = [ "7-secrets" ];
    };
  };
}
