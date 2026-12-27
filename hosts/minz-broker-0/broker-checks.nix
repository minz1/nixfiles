{
  assertionCheck,
  fleet,
  host,
  lib,
  nixosConfigurations,
  pkgs,
  topology,
}:
let
  brokerHost = "minz-broker-0";
  committedAgentCa = ../minz-pki-0/broker_agent_ca.crt;
  hasCommittedAgentCa = builtins.pathExists committedAgentCa;
  configuredAgentCa = host.config.homelab.broker.api.clientCaFile or null;
  internalCaFiles = import ../../common/internal-ca.nix;

  acceptedRules =
    cfg:
    lib.filter (rule: lib.hasSuffix " accept" rule) (
      lib.splitString "\n" cfg.networking.firewall.extraInputRules
    );

  mgmtIp = name: topology.nodes.${name}.networks.mgmt.ip;
  busIp = name: topology.nodes.${name}.networks.incus_bridge.ip;
  adminIps = map mgmtIp (fleet.withRole "admin-client");
  uiDeviceIps = map mgmtIp (
    lib.attrNames (lib.filterAttrs (_: n: lib.elem "broker-ui" n.allowedServices) topology.nodes)
  );
  monitorIp = busIp topology.services.loki.host;
  desktopIp = mgmtIp "minz-desktop";
  laptopIp = mgmtIp "minz-laptop";

  accept =
    sources: port:
    "ip saddr { ${lib.concatStringsSep ", " sources} } tcp dport ${toString port} accept";

  expected =
    apiSources:
    [
      (accept [ (busIp topology.services.step-ca.host) ] 80)
      (accept adminIps 22)
      (accept (adminIps ++ uiDeviceIps ++ [ monitorIp ]) topology.services.broker-ui.port)
    ]
    ++ lib.optional (apiSources != [ ]) (accept apiSources 8443)
    ++ [ "ip saddr ${monitorIp} tcp dport ${toString topology.hostPorts.node-exporter} accept" ];

  expectedClosed = expected [ ];
  expectedOpenOne = expected [ desktopIp ];
  expectedOpenTwo = expected [
    desktopIp
    laptopIp
  ];

  dummyCa = builtins.toFile "check-agent-ca.crt" "placeholder";

  openOneSource =
    (host.extendModules {
      modules = [
        {
          homelab.broker = {
            apiListener = true;
            api = {
              clientCaFile = dummyCa;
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
            };
          };
        }
      ];
    }).config;

  openTwoSources =
    (host.extendModules {
      modules = [
        {
          homelab.broker = {
            apiListener = true;
            api = {
              clientCaFile = dummyCa;
              identities = [
                {
                  uri = "spiffe://minz1.com/agent/minz-desktop";
                  source = desktopIp;
                }
                {
                  uri = "spiffe://minz1.com/agent/minz-laptop";
                  source = laptopIp;
                }
              ];
            };
          };
        }
      ];
    }).config;

  plain = v: builtins.unsafeDiscardStringContext (builtins.toJSON v);
  storeDir = "${builtins.storeDir}/";
  inStore = path: lib.hasPrefix storeDir path;

  certSuffixes = [
    ".cer"
    ".crt"
    ".pem"
  ];
  isCertFile =
    name: source:
    lib.hasPrefix "ssl/" name
    || lib.hasPrefix "pki/" name
    || lib.hasPrefix "step-ca/" name
    || lib.hasPrefix "caddy/" name
    || lib.hasPrefix "nginx/" name
    || lib.any (suffix: lib.hasSuffix suffix name || lib.hasSuffix suffix source) certSuffixes;

  nonBrokerRefs = lib.concatLists (
    lib.mapAttrsToList (
      name: h:
      let
        c = h.config;
      in
      lib.optionals (name != brokerHost) (
        lib.optional (
          (c.environment.etc."broker/agent-ca.crt".enable or false)
        ) "${name}: enables /etc/broker/agent-ca.crt"
        ++ lib.optional (
          (c.homelab.broker.api.clientCaFile or null) != null
        ) "${name}: sets homelab.broker.api.clientCaFile"
      )
    ) nixosConfigurations
  );

  trustMaterialOf =
    name: h:
    let
      c = h.config;
      etcEntries = lib.filterAttrs (
        k: e: e.enable && !(name == brokerHost && k == "broker/agent-ca.crt")
      ) c.environment.etc;
      etcTexts = lib.mapAttrs (_: e: e.text) (lib.filterAttrs (_: e: e.text != null) etcEntries);
    in
    plain {
      pkiCertificates = c.security.pki.certificates;
      etc = etcTexts;
      caddy = lib.optionalAttrs (c.services.caddy.enable or false) {
        inherit (c.services.caddy)
          settings
          extraConfig
          globalConfig
          configFile
          virtualHosts
          ;
      };
      loki = lib.optionalAttrs (c.services.loki.enable or false) c.services.loki.configuration;
      nodeExporter = lib.optionals (c.services.prometheus.exporters.node.enable or false
      ) c.services.prometheus.exporters.node.extraFlags;
      nginx = lib.optionalAttrs (c.services.nginx.enable or false) {
        inherit (c.services.nginx)
          appendHttpConfig
          commonHttpConfig
          virtualHosts
          ;
      };
      stepCa = lib.optionalAttrs (c.services.step-ca.enable or false) c.services.step-ca.settings;
    };

  trustFilesOf =
    name: h:
    let
      c = h.config;
      etcSources = lib.mapAttrs' (_: e: lib.nameValuePair e.target "${e.source}") (
        lib.filterAttrs (
          k: e: e.enable && !(name == brokerHost && k == "broker/agent-ca.crt")
        ) c.environment.etc
      );
    in
    lib.filter inStore (
      map (f: "${f}") c.security.pki.certificateFiles
      ++ lib.attrValues (lib.filterAttrs isCertFile etcSources)
    );

  allTrustFiles = lib.unique (
    map (f: "${f}") internalCaFiles
    ++ lib.concatLists (lib.mapAttrsToList trustFilesOf nixosConfigurations)
  );

  agentCaFiles = lib.unique (
    lib.optional hasCommittedAgentCa "${committedAgentCa}"
    ++ lib.optional (configuredAgentCa != null) "${configuredAgentCa}"
  );

  brokerReadable = lib.concatLists (
    lib.filter lib.isList (
      builtins.split "\"([^\"]*)\"" (
        lib.head (
          lib.splitString ")" (
            lib.elemAt (lib.splitString "\nBROKER_READABLE = (" (builtins.readFile ../../scripts/sops_policy_check.py)) 1
          )
        )
      )
    )
  );
  sopsRules = builtins.readFile ../../.sops.yaml;
  productionSecrets = host.config.homelab.broker.secrets.files;
  unanchoredRecipients = lib.concatMap (
    f:
    map (r: "${f.file}: ${r.name}") (
      lib.filter (r: !lib.hasInfix "\n  - &${r.name} ${r.key}\n" sopsRules) f.recipients
    )
  ) productionSecrets;
  noisySecretTargets = lib.filter (
    name:
    nixosConfigurations ? ${name}
    && lib.elem "secretChanges" (nixosConfigurations.${name}.config.sops.log or [ ])
  ) (map (f: lib.removeSuffix ".yaml" (lib.removePrefix "secrets/" f.file)) productionSecrets);
in
{
  broker-firewall-assertions =
    let
      closed = acceptedRules host.config;
      one = acceptedRules openOneSource;
      two = acceptedRules openTwoSources;
    in
    lib.throwIfNot (closed == expectedClosed)
      "minz-broker-0 (apiListener=false) accepts ${builtins.toJSON closed}, expected ${builtins.toJSON expectedClosed}"
      (
        lib.throwIf (lib.hasInfix "8443" host.config.networking.firewall.extraInputRules)
          "minz-broker-0 (apiListener=false) mentions port 8443 in extraInputRules"
          (
            lib.throwIfNot (one == expectedOpenOne)
              "minz-broker-0 (apiListener=true, one source) accepts ${builtins.toJSON one}, expected ${builtins.toJSON expectedOpenOne}"
              (
                lib.throwIfNot (two == expectedOpenTwo)
                  "minz-broker-0 (apiListener=true, two sources) accepts ${builtins.toJSON two}, expected ${builtins.toJSON expectedOpenTwo}"
                  (
                    assertionCheck "broker-firewall-assertions" host { } {
                      "opens a firewall port to every source".networking.firewall.allowedTCPPorts = [ 443 ];
                      "only lo may be a trusted".networking.firewall.trustedInterfaces = [ "enp5s0" ];
                      "the source limits need the nftables".networking.nftables.enable = lib.mkForce false;
                      "needs homelab.broker.api.clientCaFile".homelab.broker = {
                        apiListener = true;
                        api.identities = [
                          {
                            uri = "spiffe://minz1.com/agent/minz-desktop";
                            source = desktopIp;
                          }
                        ];
                      };
                      "needs homelab.broker.api.identities".homelab.broker = {
                        apiListener = true;
                        api.clientCaFile = dummyCa;
                      };
                      "settings require homelab.broker.apiListener".homelab.broker.api.clientCaFile = dummyCa;
                      "requires at least one device-bound passkey".homelab.broker.passkeyPolicy.enforce = true;
                      "requires homelab.broker.apiListener and homelab.broker.unitActions".homelab.broker.leases.enable =
                        true;
                      "maxDurationSeconds must be between 1 and 1800".homelab.broker.leases.maxDurationSeconds = 1801;
                      "maxUses must be between 1 and 10".homelab.broker.leases.maxUses = 11;
                    }
                  )
              )
          )
      );

  broker-release-assertions =
    let
      key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    in
    assertionCheck "broker-release-assertions" host
      {
        homelab.broker = {
          apiListener = true;
          api = {
            clientCaFile = dummyCa;
            identities = [
              {
                uri = "spiffe://minz1.com/publisher/minz-desktop";
                source = desktopIp;
              }
            ];
            publisherKeys = [
              {
                id = "check-1";
                public_key = "placeholder";
              }
            ];
          };
          hostKeys = {
            minz-git-0 = key;
            minz-unifi-0 = key;
          };
          releases = {
            enable = true;
            signersFile = builtins.toFile "check-release-signers" "owner namespaces=\"git\" ${key}\n";
          };
          targets = [ "minz-unifi-0" ];
        };
      }
      {
        "needs release keys in signersFile".homelab.broker.releases.signersFile =
          lib.mkForce ../../common/release-signers;
        "needs homelab.broker.targets and homelab.broker.api.publisherKeys" = [
          { homelab.broker.targets = lib.mkForce [ ]; }
          { homelab.broker.api.publisherKeys = lib.mkForce [ ]; }
        ];
        "has no host key for minz-git-0".homelab.broker.hostKeys = lib.mkForce { minz-unifi-0 = key; };
      };

  broker-secrets-assertions =
    let
      hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
      ageKey = letter: "age1${lib.concatStrings (lib.genList (_: letter) 58)}";
      recipient = name: letter: {
        inherit name;
        key = ageKey letter;
      };
      recipients = [
        (recipient "minz-unifi-0" "q")
        (recipient "minz-desktop" "p")
        (recipient "minz-broker-0-rpc" "z")
      ];
      rotated = {
        name = "check_token";
        generator = "alnum32";
      };
      good = {
        file = "secrets/minz-unifi-0.yaml";
        inherit recipients;
        keys = [ rotated ];
      };
      files = list: { homelab.broker.secrets.files = lib.mkForce list; };
      changed = change: files [ (good // change) ];
      unfit =
        file:
        let
          name = lib.removeSuffix ".yaml" (baseNameOf file);
        in
        changed {
          inherit file;
          recipients = [ (recipient name "q") ] ++ lib.tail recipients;
        };
    in
    lib.throwIfNot
      (lib.sort lib.lessThan (map (f: f.file) productionSecrets) == lib.sort lib.lessThan brokerReadable)
      "minz-broker-0: homelab.broker.secrets.files and BROKER_READABLE in scripts/sops_policy_check.py list different files"
      (
        lib.throwIf (unanchoredRecipients != [ ])
          "minz-broker-0: recipients that .sops.yaml doesn't anchor under that name: ${lib.concatStringsSep "; " unanchoredRecipients}"
          (
            lib.throwIf (noisySecretTargets != [ ])
              "minz-broker-0: secret targets log key names (remove secretChanges from sops.log): ${lib.concatStringsSep ", " noisySecretTargets}"
              (
                assertionCheck "broker-secrets-assertions" host
                  {
                    homelab.broker = {
                      targets = [ "minz-unifi-0" ];
                      hostKeys = {
                        minz-git-0 = hostKey;
                        minz-unifi-0 = hostKey;
                      };
                      secrets.files = [ good ];
                    };
                  }
                  {
                    "may not hold a secret of secrets/minz-pki-0.yaml" = unfit "secrets/minz-pki-0.yaml";
                    "may not hold a secret of secrets/minz-broker-0.yaml" = unfit "secrets/minz-broker-0.yaml";
                    "may not hold a secret of secrets/minz-vultr-nix-0.yaml" = unfit "secrets/minz-vultr-nix-0.yaml";
                    "may not hold a secret of secrets/minz-desktop.yaml" = unfit "secrets/minz-desktop.yaml";
                    "may not hold a secret of secrets/shared/restic.yaml" = unfit "secrets/shared/restic.yaml";
                    "may not hold a secret of secrets/ca.yaml" = unfit "secrets/ca.yaml";
                    "lists a file twice" = files [
                      good
                      good
                    ];
                    "needs exactly the recipients" = [
                      (changed { recipients = lib.take 2 recipients; })
                      (changed { recipients = recipients ++ [ (recipient "intruder" "r") ]; })
                      (changed { recipients = lib.take 2 recipients ++ [ (recipient "minz-broker-0" "z") ]; })
                    ];
                    "needs a different age recipient" = [
                      (changed { recipients = lib.take 2 recipients ++ [ (recipient "minz-broker-0-rpc" "q") ]; })
                      (changed { recipients = lib.take 2 recipients ++ [ (recipient "minz-broker-0-rpc" "b") ]; })
                    ];
                    "has an invalid or repeated key name" = [
                      (changed { keys = [ (rotated // { name = "sops"; }) ]; })
                      (changed { keys = [ (rotated // { name = "a b"; }) ]; })
                      (changed { keys = [ (rotated // { name = "a_unencrypted"; }) ]; })
                      (changed {
                        keys = [
                          rotated
                          rotated
                        ];
                      })
                    ];
                    "needs homelab.broker.targets, which anchor" = {
                      homelab.broker.targets = lib.mkForce [ ];
                    };
                    "keeps its age key and repository below" = [
                      { homelab.broker.secrets.age_key_file = "/run/secrets/age.key"; }
                      { homelab.broker.secrets.repo_dir = "/var/lib/broker/../elsewhere"; }
                    ];
                  }
              )
          )
      );

  broker-agent-ca =
    lib.throwIf (nonBrokerRefs != [ ]) "broker-agent-ca: ${lib.concatStringsSep "; " nonBrokerRefs}"
      (
        pkgs.runCommand "broker-agent-ca"
          {
            nativeBuildInputs = [
              pkgs.coreutils
              pkgs.gnugrep
              pkgs.openssl
            ];
            materials = lib.mapAttrs trustMaterialOf nixosConfigurations;
            trustFiles = allTrustFiles;
            caFiles = agentCaFiles;
            __structuredAttrs = true;
          }
          ''
            fail() {
              echo "broker-agent-ca: $*" >&2
              exit 1
            }

            check_ca_cert() {
              local file=$1 count text
              count=$(grep -c -- '-----BEGIN CERTIFICATE-----' "$file" || true)
              [ "$count" -eq 1 ] || return 1
              openssl verify -CAfile "$file" "$file" > /dev/null 2>&1 || return 1
              text=$(openssl x509 -in "$file" -noout -text 2> /dev/null) || return 1
              grep -Fq "CA:TRUE, pathlen:0" <<< "$text" || return 1
            }

            cert_marks() {
              local file=$1 fp
              fp=$(openssl x509 -in "$file" -noout -fingerprint -sha256 | sed 's/^[^=]*=//')
              printf '%s\n' "$file"
              printf '%s\n' "$fp"
              printf '%s\n' "''${fp//:/}" | tr '[:upper:]' '[:lower:]'
              openssl x509 -in "$file" -outform PEM | grep -v '^-----' | awk 'length($0) >= 32'
            }

            scan_tree() {
              local root=$1 ca=$2 marks
              marks=$(mktemp)
              cert_marks "$ca" > "$marks"
              if grep -r -a -F -f "$marks" "$root" > /dev/null 2>&1; then
                rm -f "$marks"
                return 1
              fi
              rm -f "$marks"
              return 0
            }

            mkdir -p fleet/hosts fleet/files
            for name in "''${!materials[@]}"; do
              printf '%s\n' "''${materials[$name]}" > "fleet/hosts/$name.json"
            done
            index=0
            for file in "''${trustFiles[@]}"; do
              cp -rL --no-preserve=mode "$file" "fleet/files/$index-$(basename "$file")"
              index=$((index + 1))
            done

            for ca in "''${caFiles[@]}"; do
              check_ca_cert "$ca" || fail "$ca is not a single self-signed pathlen:0 CA certificate"
              scan_tree fleet "$ca" || fail "broker agent CA $ca leaked into a fleet trust store or non-broker config"
            done

            mkdir -p synth
            cat > synth/good.cnf << 'EOF'
            [req]
            distinguished_name = dn
            x509_extensions = v3_ca
            prompt = no
            [dn]
            CN = synthetic-broker-agent-ca
            [v3_ca]
            basicConstraints = critical, CA:TRUE, pathlen:0
            keyUsage = critical, keyCertSign, cRLSign
            EOF
            openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out synth/good.key
            openssl req -x509 -new -key synth/good.key -days 30 -sha256 -config synth/good.cnf -out synth/good.crt

            cat > synth/bad.cnf << 'EOF'
            [req]
            distinguished_name = dn
            x509_extensions = v3_ca
            prompt = no
            [dn]
            CN = synthetic-bad-ca
            [v3_ca]
            basicConstraints = critical, CA:TRUE, pathlen:1
            keyUsage = critical, keyCertSign, cRLSign
            EOF
            openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out synth/bad.key
            openssl req -x509 -new -key synth/bad.key -days 30 -sha256 -config synth/bad.cnf -out synth/bad.crt

            check_ca_cert synth/good.crt || fail "self-test: valid pathlen:0 CA was rejected"
            if check_ca_cert synth/bad.crt; then
              fail "self-test: pathlen:1 CA was accepted"
            fi
            scan_tree fleet synth/good.crt || fail "self-test: clean fleet matched synthetic CA"

            for place in hosts/minz-obs-0.json files/internal-ca.crt hosts/minz-broker-0.json; do
              rm -rf planted
              mkdir -p planted/hosts planted/files
              cat synth/good.crt > "planted/$place"
              if scan_tree planted synth/good.crt; then
                fail "self-test: synthetic agent CA planted in $place went unnoticed"
              fi
            done

            rm -rf planted
            mkdir -p planted/hosts planted/files
            printf '{"caddy":{"extraConfig":"tls_trust_pool file synth/good.crt"}}\n' > planted/hosts/minz-obs-0.json
            if scan_tree planted synth/good.crt; then
              fail "self-test: synthetic agent CA path reference went unnoticed"
            fi

            touch "$out"
          ''
      );
}
