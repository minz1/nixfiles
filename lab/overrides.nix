{
  fixtures,
  identities,
  labTopology,
}:
{
  config,
  hostName,
  lib,
  node,
  options,
  pkgs,
  ...
}:
let
  cfg = config.lab;
  inherit (labTopology) interfaces vlans;
  root = identities.certificates.root.pem;
  secretKeys = lib.unique (lib.mapAttrsToList (_: s: s.key) config.sops.secrets);
  sopsFile =
    pkgs.runCommand "lab-secrets.yaml"
      {
        nativeBuildInputs = [
          pkgs.jq
          pkgs.sops
        ];
        keys = builtins.toJSON secretKeys;
        files = builtins.toJSON cfg.secretFiles;
        inherit (identities) age;
      }
      ''
        jq -n --argjson keys "$keys" \
          '$keys | map({ key: ., value: "lab-dummy-0123456789abcdef0123456789" }) | from_entries' > plain.json
        while IFS=$'\t' read -r key file; do
          jq --arg key "$key" --rawfile value "$file" '.[$key] = $value' plain.json > next.json
          mv next.json plain.json
        done < <(jq -nr --argjson files "$files" '$files | to_entries[] | [ .key, .value ] | @tsv')
        sops encrypt --age "$age" --input-type json --output-type yaml plain.json > $out
      '';
  unrelated = {
    minz-obs-0 = {
      services = [
        "adguard-exporter"
        "forgejo-advisory-check"
        "obs-deadman"
        "prometheus-blackbox-exporter"
      ];
      timers = [
        "forgejo-advisory-check"
        "obs-deadman"
      ];
    };
  };
  off =
    kind:
    lib.genAttrs unrelated.${hostName}.${kind} (_: {
      enable = lib.mkForce false;
    });
in
{
  imports = [ ./tap.nix ];

  options.lab = {
    secretFiles = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Files whose content replaces the dummy value of a sops key.";
    };
    trimUnrelated = lib.mkOption {
      type = lib.types.bool;
      default = unrelated ? ${hostName};
      defaultText = lib.literalExpression "whether the host has unrelated workloads";
      description = "Turn off workloads that no lab part looks at.";
    };
    persistInMemory = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Keep /persist in memory instead of on an empty disk.";
    };
    bootable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Boot through systemd-boot from a disk that survives a power cut.";
    };
  };

  options.sops.secrets = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule { config.sopsFile = lib.mkOverride 10 "${sopsFile}"; }
    );
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = node.networks ? incus_bridge;
          message = "lab/overrides.nix: only guests on the bridge have lab nodes, ${hostName} isn't one";
        }
      ];

      system.switch.enable = true;
      services.timesyncd.enable = lib.mkForce false;
      virtualisation.incus.agent.enable = lib.mkForce false;
      virtualisation.quadlet.containers = lib.mkForce { };
      virtualisation.quadlet.images = lib.mkForce { };
      disko.enableConfig = false;

      virtualisation.cores = 2;
      virtualisation.interfaces = lib.mapAttrs' (
        network: _:
        lib.nameValuePair interfaces.${network} {
          vlan = vlans.${network};
          assignIP = false;
        }
      ) (lib.intersectAttrs { inherit (interfaces) incus_bridge home_lan; } node.networks);
      systemd.network.networks."05-lab-eth0" = {
        matchConfig.Name = "eth0";
        linkConfig.Unmanaged = true;
      };
      networking.extraHosts = lib.mkForce labTopology.hostTable;

      security.pki.certificateFiles = lib.mkForce [ (pkgs.writeText "lab-root.crt" root) ];
      environment.etc."ssl/internal-ca.crt".text = lib.mkForce root;

      sops = {
        defaultSopsFile = lib.mkForce "${sopsFile}";
        validateSopsFiles = false;
        age.sshKeyPaths = lib.mkForce [ ];
        age.keyFile = "/run/lab-age.key";
        gnupg.sshKeyPaths = lib.mkForce [ ];
      };
      system.activationScripts.labAge = "install -m 0400 ${fixtures}/age.txt /run/lab-age.key";
      system.activationScripts.setupSecrets.deps = [ "labAge" ];
    }

    (lib.mkIf cfg.persistInMemory {
      virtualisation.fileSystems."/persist" = {
        device = "none";
        fsType = "tmpfs";
        neededForBoot = true;
      };
    })

    (lib.mkIf (!cfg.persistInMemory) {
      virtualisation.emptyDiskImages = [ 2048 ];
      virtualisation.fileSystems."/persist" = {
        device = if cfg.bootable then "/dev/vdb" else "/dev/vda";
        fsType = "ext4";
        autoFormat = true;
        neededForBoot = true;
      };
    })

    (lib.mkIf (!cfg.bootable) { virtualisation.diskImage = null; })

    (lib.mkIf cfg.bootable {
      virtualisation = {
        useBootLoader = true;
        useEFIBoot = true;
        diskSize = 8192;
      };
      boot.growPartition = true;
    })

    (lib.optionalAttrs (options.homelab ? agentHost) {
      homelab.agentHost.package = lib.mkForce pkgs.hello;
      systemd.services.agent-t3.enable = lib.mkForce false;
    })

    (lib.mkIf (cfg.trimUnrelated && unrelated ? ${hostName}) {
      systemd.services = off "services";
      systemd.timers = off "timers";
    })

    (lib.mkIf (hostName == "minz-obs-0") {
      services.grafana.declarativePlugins = with pkgs.grafanaPlugins; [
        loki
        prometheus
      ];
    })

    (lib.mkIf (hostName == "minz-pki-0") {
      environment.etc."step-ca/certs/root_ca.crt".source =
        lib.mkForce
          config.environment.etc."ssl/internal-ca.crt".source;
      environment.etc."step-ca/certs/intermediate_ca.crt".source =
        lib.mkForce "${fixtures}/intermediate.crt";
      lab.secretFiles.step_ca_intermediate_key = "${fixtures}/intermediate.key";
    })
  ];
}
