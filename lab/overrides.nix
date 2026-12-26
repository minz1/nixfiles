{
  ageKeys,
  brokerHost,
  configOf,
  dummySecret,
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
        jq -n --argjson keys "$keys" --arg dummy '${dummySecret}' \
          '$keys | map({ key: ., value: $dummy }) | from_entries' > plain.json
        while IFS=$'\t' read -r key file; do
          jq --arg key "$key" --rawfile value "$file" '.[$key] = $value' plain.json > next.json
          mv next.json plain.json
        done < <(jq -nr --argjson files "$files" '$files | to_entries[] | [ .key, .value ] | @tsv')
        sops encrypt --age "$age" --input-type json --output-type yaml plain.json > $out
      '';
  targetKeys = lib.optionals (options.homelab ? brokerTarget && config.homelab.brokerTarget.enable) [
    "ssh_host_ed25519_key"
    "ssh_host_ed25519_key.pub"
  ];
  brokered = options.homelab ? broker && config.homelab.broker.targets != [ ];
  sealsSecrets = options.homelab ? broker && config.homelab.broker.secrets.files != [ ];
  brokerFields = pkgs.writeText "lab-broker-fields.json" (
    builtins.toJSON {
      heartbeat_seconds = cfg.heartbeatSeconds;
      passkeys = with identities.passkeys; [
        phone
        yubikey
      ];
      ui_tls.roots_file = "${fixtures}/ui-ca.crt";
    }
  );
  labBroker =
    serviceConfig:
    let
      path = configOf { config.systemd.services.broker = { inherit serviceConfig; }; };
      changed =
        pkgs.runCommand "lab-broker.json"
          {
            nativeBuildInputs = [
              pkgs.jq
              pkgs.minz-broker
            ];
          }
          ''
            jq --slurpfile lab ${brokerFields} '. * $lab[0]' ${path} > merged.json
            keys='{}'
            for key in ${fixtures}/ssh-host-*.pub; do
              host=''${key##*/ssh-host-}
              keys=$(jq -c --arg host "''${host%.pub}" --arg key "$(cut -d ' ' -f 1,2 "$key")" \
                '.[$host] = $key' <<< "$keys")
            done
            jq --argjson keys "$keys" \
              'if .targets then .targets |= map(.host_key = $keys[.host]) else . end' merged.json > $out
            minz-broker --config $out --check-config
          '';
    in
    if path == null then
      throw "lab/overrides.nix: can't tell which configuration broker.service reads"
    else
      serviceConfig
      // {
        ExecStart = map (builtins.replaceStrings [ path ] [ "${changed}" ]) (
          lib.toList serviceConfig.ExecStart
        );
      };
  uiCert = "broker.minz1.com";
  ownName = "${hostName}.internal";
  ownCertificate =
    pkgs.runCommand "lab-certificate-${hostName}" { nativeBuildInputs = [ pkgs.openssl ]; }
      ''
        mkdir $out
        openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=${ownName} \
          -keyout $out/key.pem -out request.pem
        printf 'subjectAltName=DNS:%s,IP:%s\nextendedKeyUsage=serverAuth,clientAuth\n' \
          ${ownName} ${node.networks.incus_bridge.ip} > extensions
        openssl x509 -req -in request.pem -days 3650 -extfile extensions -out $out/cert.pem \
          -CA ${fixtures}/intermediate.crt -CAkey ${fixtures}/intermediate.key
        openssl verify -CAfile ${fixtures}/root.crt -untrusted ${fixtures}/intermediate.crt $out/cert.pem
        cat $out/cert.pem ${fixtures}/intermediate.crt > $out/fullchain.pem
        chmod a+r $out/key.pem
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
    heartbeatSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = "Seconds between two heartbeats of the lab's broker.";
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
    ownCertificate = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Give the host a certificate of the lab's CA, for parts without step-ca.";
    };
  };

  options.sops.secrets = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule { config.sopsFile = lib.mkOverride 10 "${sopsFile}"; }
    );
  };

  options.systemd.services = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        {
          options.serviceConfig = lib.mkOption {
            apply = v: if hostName == brokerHost && name == "broker" then labBroker v else v;
          };
        }
      )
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
      system.activationScripts.setupSecrets = lib.mkIf (config.sops.secrets != { }) {
        deps = [ "labAge" ];
      };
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
      system.activationScripts.labGrow = ''
        (
          export PATH=${
            lib.makeBinPath [
              pkgs.cloud-utils.guest
              pkgs.coreutils
              pkgs.gawk
              pkgs.gnugrep
              pkgs.gnused
              pkgs.e2fsprogs
              pkgs.util-linux
            ]
          }
          growpart /dev/vda 2 || [ $? -eq 1 ]
          resize2fs /dev/vda2
        )
      '';
    })

    (lib.mkIf cfg.ownCertificate {
      systemd.services."acme-${ownName}".script = lib.mkForce ''
        install -m 0640 ${ownCertificate}/key.pem out/key.pem
        install -m 0640 ${fixtures}/intermediate.crt out/chain.pem
        install -m 0640 ${ownCertificate}/fullchain.pem out/fullchain.pem
        install -m 0640 ${ownCertificate}/fullchain.pem out/cert.pem
        cat out/key.pem out/fullchain.pem > out/full.pem
      '';
      systemd.services."acme-order-renew-${ownName}".script = lib.mkForce "test -e out/fullchain.pem";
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

    (lib.mkIf (hostName == brokerHost) {
      systemd.services."acme-${uiCert}".script = lib.mkForce ''
        [ ! -e out/fullchain.pem ] || exit 0
        install -m 0640 ${fixtures}/ui.key out/key.pem
        install -m 0640 ${fixtures}/ui-ca.crt out/chain.pem
        install -m 0640 ${fixtures}/ui.crt out/cert.pem
        install -m 0640 ${fixtures}/ui.crt out/fullchain.pem
        cat out/key.pem out/fullchain.pem > out/full.pem
      '';
      systemd.services."acme-order-renew-${uiCert}".enable = lib.mkForce false;
      systemd.timers."acme-renew-${uiCert}".enable = lib.mkForce false;
    })

    (lib.mkIf (targetKeys != [ ] && cfg.bootable) {
      system.activationScripts.persist-files.deps = [ "labHostKey" ];
      system.activationScripts.labHostKey = lib.concatMapStringsSep "\n" (
        name:
        let
          key = "${fixtures}/${
            builtins.replaceStrings [ "ssh_host_ed25519_key" ] [ "ssh-host-${hostName}" ] name
          }";
        in
        "${pkgs.diffutils}/bin/cmp -s ${key} /persist/etc/ssh/${name} || install -D -m 0600 ${key} /persist/etc/ssh/${name}"
      ) targetKeys;
    })

    (lib.mkIf (targetKeys != [ ] && !cfg.bootable) {
      system.activationScripts.labHostKey = {
        deps = [ "etc" ] ++ lib.optional (config.system.activationScripts ? persist-files) "persist-files";
        text = lib.concatMapStringsSep "\n" (
          name:
          "install -m 0600 ${fixtures}/${
            builtins.replaceStrings [ "ssh_host_ed25519_key" ] [ "ssh-host-${hostName}" ] name
          } /etc/ssh/${name}"
        ) targetKeys;
      };
    })

    (lib.mkIf (hostName == brokerHost && brokered) {
      system.activationScripts.labBrokerJwk = {
        deps = [
          "users"
          "groups"
        ];
        text = ''
          install -d -m 0700 -o broker -g broker /persist/var/lib/broker
          install -m 0400 -o broker -g broker ${fixtures}/broker-ssh.jwk /persist/var/lib/broker/ssh-ca-jwk.json
        '';
      };
    })

    (lib.optionalAttrs (options.homelab ? broker) {
      lab.secretFiles = lib.mkIf (config.homelab.broker.releases.enable || sealsSecrets) {
        broker_git_deploy_key = "${fixtures}/ssh-client";
      };
    })

    (lib.mkIf (hostName == brokerHost && sealsSecrets) {
      system.activationScripts.labBrokerAgeKey = {
        deps = [
          "users"
          "groups"
        ];
        text = ''
          install -d -m 0700 -o broker -g broker /persist/var/lib/broker
          install -m 0400 -o broker -g broker ${ageKeys}/rpc.txt /persist/var/lib/broker/sops-rpc-age.key
        '';
      };
    })

    (lib.mkIf (hostName == "minz-pki-0") {
      environment.etc."step-ca/certs/root_ca.crt".source =
        lib.mkForce
          config.environment.etc."ssl/internal-ca.crt".source;
      environment.etc."step-ca/certs/intermediate_ca.crt".source =
        lib.mkForce "${fixtures}/intermediate.crt";
      lab.secretFiles.step_ca_intermediate_key = "${fixtures}/intermediate.key";
    })

    (lib.mkIf (hostName == "minz-pki-0" && config.homelab.brokerCa.enable) {
      system.activationScripts.labUserCa = "install -D -m 0600 ${fixtures}/ssh-user-ca /persist/etc/step-ca-ssh/user_ca";
    })
  ];
}
