{
  fixtures,
  identities,
  lib,
  topology,
}:
let
  unitActions = import ../modules/lib/broker-unit-actions.nix { inherit lib; };
  offered = host: { homelab.brokerTarget.unitActions = unitActions.onHost host; };
  desktopIp = topology.nodes.minz-desktop.networks.mgmt.ip;
  targets = [
    "minz-unifi-0"
    "minz-runner-0"
  ];
  placeholderKey =
    letter: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA${lib.concatStrings (lib.genList (_: letter) 42)}";
  target.homelab.brokerTarget = {
    enable = true;
    caPublicKey = builtins.toFile "user_ca.pub" "${identities.ssh.user-ca.public}\n";
  };
  deployable.homelab.brokerTarget.publisherKeys = [
    { inherit (identities.publishers.manifest) id public_key; }
  ];
  releaseSigners = builtins.toFile "release-signers" ''
    lab-release namespaces="git" ${identities.ssh.release.public}
  '';
  switches = {
    "3" = {
      minz-broker-0 = {
        homelab.broker = {
          apiListener = true;
          api = {
            clientCaFile = "${fixtures}/agent-ca.crt";
            identities = [
              {
                uri = "spiffe://minz1.com/agent/minz-desktop";
                source = desktopIp;
              }
              {
                uri = "spiffe://minz1.com/publisher/minz-desktop";
                source = desktopIp;
              }
            ];
            publisherKeys = [
              {
                inherit (identities.publishers.manifest) id public_key;
              }
            ];
          };
        };
      };
      minz-obs-0 = {
        homelab.brokerAlerts.apiAuthFailed = true;
      };
    };
    "4" = {
      minz-pki-0.homelab = {
        brokerCa = {
          enable = true;
          brokeredHosts = targets;
          jwk = identities.jwks.broker-ssh;
        };
        brokerEvidence.enable = true;
      };
      minz-broker-0.homelab.broker = {
        inherit targets;
        hostKeys = lib.listToAttrs (
          lib.zipListsWith (host: letter: lib.nameValuePair host (placeholderKey letter)) targets [
            "a"
            "b"
          ]
        );
      };
      minz-obs-0.homelab.brokerAlerts = {
        caFingerprint = identities.ssh.user-ca.fingerprint;
        brokeredHosts = targets;
      };
      minz-unifi-0 = target;
      minz-runner-0 = target;
    };
    "5" = {
      minz-pki-0.homelab.brokerCa.allowOps = true;
      minz-broker-0.homelab.broker.unitActions = unitActions.onTargets targets;
      minz-unifi-0 = offered "minz-unifi-0";
      minz-runner-0 = offered "minz-runner-0";
    };
    "6" = {
      minz-pki-0.homelab.brokerCa.allowActivate = true;
      minz-broker-0.homelab.broker = {
        hostKeys.minz-git-0 = identities.ssh.git-host.public;
        releases = {
          enable = true;
          signersFile = releaseSigners;
        };
      };
      minz-desktop.homelab.closurePublisher = {
        enable = true;
        gitHostKey = identities.ssh.git-host.public;
        signersFile = releaseSigners;
        signingKeyId = identities.publishers.manifest.id;
      };
      minz-obs-0.homelab.brokerAlerts.deployTxn = true;
      minz-unifi-0 = deployable;
      minz-runner-0 = deployable;
    };
    "7" = {
      minz-broker-0.homelab.broker.secrets.files = [
        {
          file = "secrets/minz-unifi-0.yaml";
          recipients = lib.mapAttrsToList (name: key: { inherit name key; }) {
            minz-broker-0-rpc = identities.secret_recipients.rpc;
            minz-desktop = identities.secret_recipients.desktop;
            minz-unifi-0 = identities.age;
          };
          keys = [
            {
              name = "lab_rotated_token";
              generator = "alnum32";
            }
          ];
        }
      ];
      minz-unifi-0.sops.log = [ "keyImport" ];
    };
  };
in
phase: host: {
  imports = lib.concatLists (
    lib.mapAttrsToList (
      opened: hosts: lib.optional (lib.toInt opened <= phase && hosts ? ${host}) hosts.${host}
    ) switches
  );
}
