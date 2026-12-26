{
  pkgs,
  lib,
  fleetJson,
  deploy-rs,
  nixos-anywhere,
  labMarks,
}:
let
  noShebang = f: lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile f);

  mkScript =
    name:
    {
      runtimeInputs ? [ ],
      bashOptions ? [
        "errexit"
        "nounset"
        "pipefail"
      ],
      runtimeEnv ? null,
    }:
    pkgs.writeShellApplication {
      inherit
        name
        runtimeInputs
        bashOptions
        runtimeEnv
        ;
      text =
        let
          body = noShebang ./${name}.sh;
        in
        lib.optionalString (lib.hasInfix "find_ram_dir" body) (noShebang ./lib.sh) + body;
    };

  noErrexit = [
    "nounset"
    "pipefail"
  ];

  tracked =
    extension: extra:
    lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.unions ([ (lib.fileset.fileFilter (f: f.hasExt extension) ../.) ] ++ extra);
    };

  p = packages;
  packages = with pkgs; {
    fleet-cli = mkScript "fleet" {
      runtimeInputs = [ jq ];
      runtimeEnv.FLEET_JSON = writeText "fleet.json" (builtins.toJSON fleetJson);
    };
    bootstrap-keygen = mkScript "bootstrap-keygen" {
      runtimeInputs = [
        coreutils
        openssh
        ssh-to-age
      ];
    };
    bootstrap-install = mkScript "bootstrap-install" {
      runtimeInputs = [
        coreutils
        git
        nixos-anywhere
      ];
    };
    bootstrap-install-vm = mkScript "bootstrap-install-vm" {
      runtimeInputs = [
        coreutils
        git
        nixos-anywhere
        p.fleet-cli
      ];
    };
    attic-push-local = mkScript "attic-push-local" {
      runtimeInputs = [
        attic-client
        coreutils
        curl
        git
        jq
        sops
        p.fleet-cli
      ];
    };
    broker-agent-enroll = mkScript "broker-agent-enroll" {
      runtimeInputs = [
        coreutils
        git
        gnugrep
        openssl
      ];
    };
    broker-audit = mkScript "broker-audit" {
      runtimeInputs = [
        coreutils
        openssh
        python3
        p.fleet-cli
      ];
      runtimeEnv.BROKER_AUDIT = ./broker_audit.py;
    };
    broker-lab = mkScript "broker-lab" {
      runtimeInputs = [
        bash
        coreutils
        findutils
        gawk
        git
        gnugrep
        jq
        procps
      ];
      runtimeEnv.LAB_MARKS = writeText "lab-marks" (lib.concatLines labMarks);
    };
    ci-affected-hosts = mkScript "ci-affected-hosts" {
      runtimeInputs = [
        curl
        findutils
        git
        jq
        p.fleet-cli
      ];
    };
    ci-build = mkScript "ci-build" {
      runtimeInputs = [ coreutils ];
    };
    caddy-pins-check = mkScript "caddy-pins-check" {
      runtimeInputs = [
        git
        jq
      ];
    };
    ci-flake-update = mkScript "ci-flake-update" {
      runtimeInputs = [
        p.ci-build
        p.fleet-cli
      ];
    };
    ci-vulnix = mkScript "ci-vulnix" {
      runtimeInputs = [
        coreutils
        curl
        git
        jq
        util-linux
        vulnix
        p.fleet-cli
      ];
    };
    deploy-adopt = mkScript "deploy-adopt" {
      runtimeInputs = [
        coreutils
        git
        gnugrep
        jq
        openssh
        p.fleet-cli
      ];
    };
    deploy-phased = mkScript "deploy-phased" {
      bashOptions = noErrexit;
      runtimeInputs = [
        coreutils
        git
        gnugrep
        p.attic-push-local
        p.deploy-retry
        p.deploy-wait-healthy
        p.fleet-cli
        p.verify-attic-closure
      ];
    };
    deploy-retry = mkScript "deploy-retry" {
      runtimeInputs = [
        coreutils
        (deploy-rs.overrideAttrs (old: {
          patches = (old.patches or [ ]) ++ [ ./deploy-rs-sudo-override.patch ];
        }))
        git
        gnugrep
        jq
        p.fleet-cli
      ];
    };
    deploy-wait-healthy = mkScript "deploy-wait-healthy" {
      runtimeInputs = [
        coreutils
        p.fleet-cli
      ];
    };
    forgejo-advisory-check = mkScript "forgejo-advisory-check" {
      runtimeInputs = [
        coreutils
        curl
        gnused
        jq
      ];
    };
    health-check = mkScript "health-check" {
      bashOptions = noErrexit;
      runtimeInputs = [
        gnugrep
        jq
        p.fleet-cli
      ];
    };
    media-api-remote = mkScript "media-api-remote" {
      runtimeInputs = [ p.fleet-cli ];
    };
    minz-broker-govulncheck = mkScript "minz-broker-govulncheck" {
      runtimeInputs = [
        govulncheck
        minz-broker.go
      ];
      runtimeEnv.BROKER_SOURCE = "${minz-broker.src}";
    };
    publisher-token-install = mkScript "publisher-token-install" {
      runtimeInputs = [
        coreutils
        git
        jq
        sops
      ];
    };
    reboot-fleet = mkScript "reboot-fleet" {
      bashOptions = noErrexit;
      runtimeInputs = [
        coreutils
        p.deploy-wait-healthy
        p.fleet-cli
      ];
    };
    release = mkScript "release" {
      runtimeInputs = [
        coreutils
        git
        gnugrep
        jq
        openssh
        p.fleet-cli
      ];
    };
    tofu-destroy-host = mkScript "tofu-destroy-host" {
      runtimeInputs = [
        git
        jq
        p.with-incus
      ];
    };
    tofu-publish-image = mkScript "tofu-publish-image" {
      runtimeInputs = [
        awscli2
        coreutils
        git
        sops
      ];
    };
    verify-attic-closure = mkScript "verify-attic-closure" {
      runtimeInputs = [
        coreutils
        curl
        findutils
        git
        jq
        p.fleet-cli
      ];
    };
    with-incus = mkScript "with-incus" {
      runtimeInputs = [
        coreutils
        git
        opentofu
        sops
      ];
    };
  };
in
{
  inherit packages;

  checks = {
    script-tests =
      pkgs.runCommand "script-tests"
        {
          nativeBuildInputs = with pkgs; [
            age
            coreutils
            git
            gnugrep
            gnused
            jq
            openssh
            openssl
            rclone
            sops
            sqlite
            busybox
          ];
        }
        ''
          cp -r ${./.} scripts
          chmod -R u+w scripts
          patchShebangs scripts
          cd scripts
          bash fleet.test.sh
          bash arr-indexer-rss-off.test.sh
          bash attic-push-local.test.sh
          bash b2-mirror.test.sh
          bash broker-agent-enroll.test.sh
          bash broker-lab.test.sh
          bash broker-recover.test.sh
          bash broker-release-manifest.test.sh
          bash ci-affected-hosts.test.sh
          bash commit-msg-check.test.sh
          bash decypharr-custom-repair.test.sh
          bash decypharr-metrics.test.sh
          bash deploy-adopt.test.sh
          bash deploy-phased.test.sh
          bash deploy-retry.test.sh
          bash drift-metrics.test.sh
          bash fleet-health.test.sh
          bash forgejo-advisory-check.test.sh
          bash health-check.test.sh
          bash media-api.test.sh
          bash publisher-token-install.test.sh
          bash release.test.sh
          bash secrets-copy.test.sh
          bash router/adguard-querylog.test.sh
          bash smart-metrics.test.sh
          bash velocity-whitelist-pull.test.sh
          bash verify-attic-closure.test.sh
          touch $out
        '';

    forgejo-bootstrap-test =
      pkgs.runCommand "forgejo-bootstrap-test"
        {
          nativeBuildInputs = with pkgs; [
            busybox
            coreutils
            forgejo
            gawk
            gnugrep
            postgresql_19
          ];
        }
        ''
          cp -r ${./.} scripts
          bash scripts/forgejo-bootstrap.test.sh
          touch $out
        '';

    audiobookshelf-bootstrap-test =
      pkgs.runCommand "audiobookshelf-bootstrap-test"
        {
          nativeBuildInputs = with pkgs; [
            bash
            coreutils
            curl
            gawk
            gnugrep
            gnused
            jq
            socat
          ];
        }
        ''
          cp -r ${./.} scripts
          bash scripts/audiobookshelf-bootstrap.test.sh
          touch $out
        '';

    bindery-bootstrap-test =
      pkgs.runCommand "bindery-bootstrap-test"
        {
          nativeBuildInputs = with pkgs; [
            bash
            busybox
            coreutils
            curl
            gawk
            gnugrep
            gnused
            jq
          ];
        }
        ''
          cp -r ${./.} scripts
          bash scripts/bindery-bootstrap.test.sh
          touch $out
        '';

    python-tests =
      pkgs.runCommand "python-tests"
        {
          nativeBuildInputs = [
            (pkgs.python3.withPackages (ps: [
              ps.flake8
              ps.ldap3
              ps.pyyaml
              ps.tomlkit
            ]))
          ];
        }
        ''
          cp -r ${tracked "py" [ ]} repo
          chmod -R u+w repo
          cd repo
          flake8 --extend-ignore E501 \
            --per-file-ignores '*/parts/*:F821 tofu/app/policies/*:F706,F821' .
          cd scripts
          for test in *_test.py; do
            python3 -W error::ResourceWarning -m unittest "''${test%.py}"
          done
          touch $out
        '';

    shellcheck = pkgs.runCommand "shellcheck" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
      cd ${tracked "sh" [ ./router/adguard-querylog ]}
      find . -name '*.sh' -print0 | xargs -0 shellcheck -x -P SCRIPTDIR
      shellcheck -s sh scripts/router/adguard-querylog
      touch $out
    '';
  };
}
