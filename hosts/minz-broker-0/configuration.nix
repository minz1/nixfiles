{
  config,
  fleet,
  hostName,
  lib,
  mkHardened,
  node,
  pkgs,
  topology,
  ...
}:

let
  cfg = config.homelab.broker;
  inherit (topology.contracts) publicHosts;
  inherit (topology.contracts.internalHosts.broker) fqdn;
  oidc = topology.contracts.oidc.broker;
  bridgeIp = node.networks.incus_bridge.ip;
  gatewayIp = topology.nodes.minz-home-nix-0.networks.incus_bridge.ip;
  uiPort = topology.services.broker-ui.port;
  apiPort = 8443;
  nodeExporterPort = topology.hostPorts.node-exporter;
  pkiHost = topology.services.step-ca.host;
  evidencePort = 9444;
  internalCert = config.security.acme.certs."${hostName}.internal".directory;
  targeted = cfg.targets != [ ];
  secretsOn = cfg.secrets.files != [ ];
  fetchesGit = cfg.releases.enable || secretsOn;
  repoUrl = "ssh://git@${gitHost}/minz1/nixfiles.git";
  brokerState = "/var/lib/broker";
  usesInternalCert = cfg.apiListener || targeted;
  addressOf =
    name:
    let
      inherit (topology.nodes.${name}) networks;
    in
    (networks.incus_bridge or networks.mgmt).ip;
  gitHost = "git.minz1.com";
  gitNode = topology.services.git-ssh.host;
  gitAddress = lib.head (lib.splitString ":" topology.nodes.minz-vultr-nix-1.networks.edge.endpoint);
  keyless = lib.filter (name: !(cfg.hostKeys ? ${name})) (
    cfg.targets ++ lib.optional fetchesGit gitNode
  );
  inherit (import ../../modules/lib/release-signers.nix { inherit lib; }) usable;
  gitSsh = import ../../modules/lib/git-ssh.nix { inherit lib pkgs; } {
    host = gitHost;
    hostKey = cfg.hostKeys.${gitNode} or "";
    keyFile = config.sops.secrets.broker_git_deploy_key.path;
  };

  ownerTool =
    name:
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = [
        pkgs.coreutils
        pkgs.sqlite
        pkgs.systemd
        pkgs.util-linux
      ];
      text = lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile ../../scripts/${name}.sh);
    };

  sshAccess = lib.optionalAttrs targeted {
    ssh_ca = {
      url = "https://${pkiHost}.internal:${toString topology.services.step-ca.port}";
      roots_file = "/etc/ssl/internal-ca.crt";
      key_file = "/var/lib/broker/ssh-ca-jwk.json";
    };
    evidence = {
      url = "https://${pkiHost}.internal:${toString evidencePort}";
      roots_file = "/etc/ssl/internal-ca.crt";
      cert_file = "${internalCert}/fullchain.pem";
      key_file = "${internalCert}/key.pem";
    };
    targets = map (name: {
      host = name;
      address = addressOf name;
      host_key = cfg.hostKeys.${name} or "";
    }) cfg.targets;
  };

  acmeDirectories = {
    production = "https://acme-v02.api.letsencrypt.org/directory";
    staging = "https://acme-staging-v02.api.letsencrypt.org/directory";
  };
  acmeDirectory = acmeDirectories.production;

  forbiddenSecretFiles = lib.head (
    lib.splitString "\n)\n" (
      lib.elemAt (lib.splitString "\nBROKER_FORBIDDEN = (\n" (builtins.readFile ../../scripts/sops_policy_check.py)) 1
    )
  );
  secretFileHost =
    file:
    let
      found = builtins.match "secrets/([a-z0-9]+(-[a-z0-9]+)*)\\.yaml" file;
    in
    if found == null then null else lib.head found;
  secretAllowed =
    file:
    let
      host = secretFileHost file;
    in
    host != null
    && (topology.nodes.${host}.kind or "device") != "device"
    && !lib.elem host (fleet.withRole "control-plane")
    && !lib.hasInfix "\"${file}\"" forbiddenSecretFiles;
  recipientNames = file: [
    (toString (secretFileHost file))
    "minz-desktop"
    "${hostName}-rpc"
  ];
  validRecipientKey = key: builtins.match "age1[023456789acdefghjklmnpqrstuvwxyz]{58}" key != null;
  validSecretKey =
    name:
    builtins.match "[A-Za-z0-9_.-]+" name != null
    && name != "sops"
    && !lib.hasSuffix "_unencrypted" name;
  secretFilesWhere = bad: map (f: f.file) (lib.filter bad cfg.secrets.files);
  inBrokerState = path: lib.hasPrefix "${brokerState}/" path && !lib.hasInfix "/.." path;

  pinnedPasskeys = import ../../common/broker-passkeys.nix;
  unsetSubject = "unset";
  ownerSubject = "84da186603954dd470cb59e86bbc47c5f36df137e3492dcd847295fad958b926";

  set = lib.concatStringsSep ", ";
  mgmtIp = name: topology.nodes.${name}.networks.mgmt.ip;
  adminIps = map mgmtIp (fleet.withRole "admin-client");
  uiDeviceIps = map (n: n.networks.mgmt.ip) (
    lib.filter (n: lib.elem "broker-ui" n.allowedServices) (lib.attrValues topology.nodes)
  );
  apiSourceIps = lib.unique (map (i: i.source) cfg.api.identities);
  monitorIp = topology.nodes.${topology.services.loki.host}.networks.incus_bridge.ip;
  endpoint =
    service:
    let
      s = topology.services.${service};
    in
    "${topology.nodes.${s.host}.networks.incus_bridge.ip} . tcp . ${toString s.port}";

  brokerConfig =
    pkgs.runCommand "broker.json"
      {
        nativeBuildInputs = [ pkgs.minz-broker ];
        value = builtins.toJSON (
          {
            state_dir = brokerState;
            ui_tls = {
              cert_file = "${config.security.acme.certs.${fqdn}.directory}/fullchain.pem";
              key_file = "${config.security.acme.certs.${fqdn}.directory}/key.pem";
              roots_file = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
              issuer_organization = "Let's Encrypt";
            };
            oidc = {
              issuer = "https://${publicHosts.auth}/application/o/${oidc.clientId}/";
              client_id = oidc.clientId;
              client_secret_file = config.sops.secrets.broker_oidc_client_secret.path;
              ca_file = "/etc/ssl/internal-ca.crt";
              subject = ownerSubject;
              group = oidc.adminGroup;
            };
            ntfy = {
              url = "https://${topology.services.services-caddy.host}.internal/";
              topic = "broker-approvals";
              username = "broker";
              password_file = config.sops.secrets.ntfy_broker_password.path;
              ca_file = "/etc/ssl/internal-ca.crt";
            };
            passkeys = pinnedPasskeys;
          }
          // lib.optionalAttrs cfg.passkeyPolicy.enforce {
            passkey_policy = {
              enforce = true;
            };
          }
          // sshAccess
          // lib.optionalAttrs secretsOn {
            secrets = {
              inherit (cfg.secrets)
                age_key_file
                git
                ref
                repo_dir
                sops
                ;
              files = map (f: {
                inherit (f) file;
                recipients = map (r: { inherit (r) key name; }) f.recipients;
                keys = map (k: { inherit (k) generator name; }) f.keys;
              }) cfg.secrets.files;
            };
          }
          // lib.optionalAttrs (cfg.unitActions != [ ]) {
            unit_actions = map (a: {
              inherit (a)
                disruptive
                host
                unit
                verbs
                ;
            }) cfg.unitActions;
          }
          // lib.optionalAttrs cfg.leases.enable {
            leases = {
              enable = true;
              max_duration_seconds = cfg.leases.maxDurationSeconds;
              max_uses = cfg.leases.maxUses;
            };
          }
          // lib.optionalAttrs (cfg.sensitivePaths != [ ]) {
            sensitive_paths = map (s: { inherit (s) label paths; }) cfg.sensitivePaths;
          }
          // lib.optionalAttrs cfg.releases.enable {
            releases = {
              repo_url = repoUrl;
              release_signers = "${cfg.releases.signersFile}";
              git = lib.getExe pkgs.gitMinimal;
              ssh = "${gitSsh}/bin/ssh";
              ssh_keygen = lib.getExe' pkgs.openssh "ssh-keygen";
            };
          }
          // lib.optionalAttrs cfg.apiListener {
            api_listener = true;
            api = {
              server_name = cfg.api.serverName;
              cert_file = cfg.api.certFile;
              key_file = cfg.api.keyFile;
              roots_file = cfg.api.rootsFile;
              client_ca_file = "/etc/broker/agent-ca.crt";
              identities = map (i: {
                inherit (i) uri source;
              }) cfg.api.identities;
            }
            // lib.optionalAttrs (cfg.api.publisherKeys != [ ]) {
              publisher_keys = map (k: {
                inherit (k) id public_key;
              }) cfg.api.publisherKeys;
            };
          }
        );
        passAsFile = [ "value" ];
      }
      ''
        cp "$valuePath" $out
        minz-broker --config $out --check-config
      '';
in
{
  options.homelab.broker = {
    passkeyPolicy = {
      enforce = lib.mkEnableOption "requiring a device-bound hardware passkey for high-risk decisions";
    };

    leases = {
      enable = lib.mkEnableOption "scoped time-bounded unit leases for ordinary hosts";
      maxDurationSeconds = lib.mkOption {
        type = lib.types.int;
        default = 1800;
        description = "Maximum lease duration in seconds (capped at 1800).";
      };
      maxUses = lib.mkOption {
        type = lib.types.int;
        default = 10;
        description = "Maximum uses per lease (capped at 10).";
      };
    };

    targets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = fleet.withRole "brokered";
      defaultText = lib.literalExpression ''fleet.withRole "brokered"'';
      description = "Hosts the broker reads and acts on over SSH; any entry turns on the SSH CA and the evidence check.";
    };

    hostKeys = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = import ../../common/ssh-host-keys.nix;
      defaultText = lib.literalExpression "import ../../common/ssh-host-keys.nix";
      description = "Pinned SSH host public key of each target.";
    };

    unitActions = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            host = lib.mkOption {
              type = lib.types.str;
              description = "Target the unit runs on.";
            };
            unit = lib.mkOption {
              type = lib.types.str;
              description = "Service unit the broker offers.";
            };
            verbs = lib.mkOption {
              type = lib.types.listOf (
                lib.types.enum [
                  "start"
                  "restart"
                ]
              );
              description = "What the broker may do with the unit.";
            };
            disruptive = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Whether running the unit interrupts a service, shown on the review page.";
            };
          };
        }
      );
      default = [ ];
      description = "Units the broker offers to start or restart, each on one of its targets.";
    };

    secrets = {
      sops = lib.mkOption {
        type = lib.types.str;
        default = lib.getExe pkgs.sops;
        defaultText = lib.literalExpression "lib.getExe pkgs.sops";
        description = "sops program the broker decrypts and encrypts with.";
      };

      git = lib.mkOption {
        type = lib.types.str;
        default = lib.getExe pkgs.gitMinimal;
        defaultText = lib.literalExpression "lib.getExe pkgs.gitMinimal";
        description = "git program the broker reads its copy of the repository with, and updates it with.";
      };

      ref = lib.mkOption {
        type = lib.types.str;
        default = "refs/heads/main";
        description = "Ref whose commit the broker takes a secret file from.";
      };

      age_key_file = lib.mkOption {
        type = lib.types.str;
        default = "${brokerState}/sops-rpc-age.key";
        description = "The broker's own age identity, made on the broker and never part of sops.";
      };

      repo_dir = lib.mkOption {
        type = lib.types.str;
        default = "${brokerState}/secrets.git";
        description = "Bare copy of the repository, which broker-secrets-fetch.service updates.";
      };

      files = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              file = lib.mkOption {
                type = lib.types.str;
                description = "Path of a host's secrets file, relative to the repository.";
              };
              recipients = lib.mkOption {
                type = lib.types.listOf (
                  lib.types.submodule {
                    options = {
                      name = lib.mkOption {
                        type = lib.types.str;
                        description = "Anchor of the recipient in .sops.yaml.";
                      };
                      key = lib.mkOption {
                        type = lib.types.str;
                        description = "age recipient.";
                      };
                    };
                  }
                );
                description = "The only keys the broker encrypts this file to.";
              };
              keys = lib.mkOption {
                type = lib.types.listOf (
                  lib.types.submodule {
                    options = {
                      name = lib.mkOption {
                        type = lib.types.str;
                        description = "Top-level key of the file that the broker may rotate.";
                      };
                      generator = lib.mkOption {
                        type = lib.types.enum [ "alnum32" ];
                        description = "How the broker makes the new value.";
                      };
                    };
                  }
                );
                default = [ ];
                description = "Keys whose values the broker may replace.";
              };
            };
          }
        );
        default = [ ];
        description = "Secret files the broker may re-encrypt. Any entry turns on the secret actions.";
      };
    };

    releases = {
      enable = lib.mkEnableOption "deployments of signed releases, whose tags the broker fetches from ${gitHost}";

      signersFile = lib.mkOption {
        type = lib.types.path;
        default = ../../common/release-signers;
        description = "SSH public keys that may sign a release tag, in the format of ssh-keygen's allowed signers.";
      };
    };

    sensitivePaths = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            label = lib.mkOption {
              type = lib.types.str;
              description = "What the review page calls a change to these paths.";
            };
            paths = lib.mkOption {
              type = lib.types.nonEmptyListOf lib.types.str;
              description = "Patterns relative to the repository; one that ends in a slash covers everything below it.";
            };
          };
        }
      );
      default = lib.optionals cfg.releases.enable (import ../../common/broker-sensitive-paths.nix);
      defaultText = lib.literalExpression "common/broker-sensitive-paths.nix once releases are on";
      description = "Paths whose changes the review page of a deployment points out.";
    };

    apiListener = lib.mkEnableOption "the agent and publisher mTLS API listener on port 8443";

    api = {
      serverName = lib.mkOption {
        type = lib.types.str;
        default = "${hostName}.internal";
        description = "TLS server name verified for the API listener certificate.";
      };

      certFile = lib.mkOption {
        type = lib.types.str;
        default = "${config.security.acme.certs."${hostName}.internal".directory}/fullchain.pem";
        defaultText = lib.literalExpression ''"/var/lib/acme/\${hostName}.internal/fullchain.pem"'';
        description = "Certificate chain served on the API listener.";
      };

      keyFile = lib.mkOption {
        type = lib.types.str;
        default = "${config.security.acme.certs."${hostName}.internal".directory}/key.pem";
        defaultText = lib.literalExpression ''"/var/lib/acme/\${hostName}.internal/key.pem"'';
        description = "Private key served on the API listener.";
      };

      rootsFile = lib.mkOption {
        type = lib.types.str;
        default = "/etc/ssl/internal-ca.crt";
        description = "CA bundle used to verify the API listener certificate before serving it.";
      };

      clientCaFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Dedicated pathlen:0 CA certificate that signs agent and publisher client certificates.";
      };

      identities = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              uri = lib.mkOption {
                type = lib.types.str;
                description = "SPIFFE URI permitted to call the API.";
              };
              source = lib.mkOption {
                type = lib.types.str;
                description = "IPv4 address from which the identity may connect.";
              };
            };
          }
        );
        default = [ ];
        description = "Agent and publisher identities accepted on the API listener.";
      };

      publisherKeys = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              id = lib.mkOption {
                type = lib.types.str;
                description = "Identifier of the pinned manifest signing key.";
              };
              public_key = lib.mkOption {
                type = lib.types.str;
                description = "Raw URL-safe base64 Ed25519 public key.";
              };
            };
          }
        );
        default = [ ];
        description = "Pinned Ed25519 keys trusted to sign release manifests.";
      };
    };
  };

  config = {
    system.stateVersion = "25.11";

    homelab.opkssh.enable = false;

    nix.gc = {
      dates = lib.mkForce "daily";
      options = lib.mkForce "--delete-older-than 3d";
    };

    warnings = lib.optional (
      ownerSubject == unsetSubject
    ) "${hostName}: ownerSubject is not set, so the broker refuses every sign-in";

    environment.systemPackages = lib.mkIf targeted (
      map ownerTool (
        [
          "broker-audit-export"
          "broker-recover"
        ]
        ++ lib.optional cfg.releases.enable "broker-release-manifest"
      )
    );

    users.groups.broker.gid = 903;
    users.users.broker = {
      isSystemUser = true;
      uid = 903;
      group = "broker";
    };

    environment.etc."broker/agent-ca.crt" = lib.mkIf cfg.apiListener {
      mode = "0444";
      source = cfg.api.clientCaFile;
    };

    sops.secrets = {
      broker_oidc_client_secret = {
        owner = "broker";
        restartUnits = [ "broker.service" ];
      };
      ntfy_broker_password = {
        owner = "broker";
        restartUnits = [ "broker.service" ];
      };
      broker_acme_dns = { };
      broker_git_deploy_key = lib.mkIf fetchesGit {
        owner = "broker";
        restartUnits = [ "broker.service" ];
      };
    };

    security.acme.certs.${fqdn} = {
      server = acmeDirectory;
      group = "broker";
      listenHTTP = null;
      dnsProvider = "desec";
      dnsResolver = "${gatewayIp}:53";
      dnsAuthoritativePropagationCheck = false;
      dnsRecursivePropagationCheck = true;
      credentialFiles.DESEC_TOKEN_FILE = config.sops.secrets.broker_acme_dns.path;
      environmentFile = pkgs.writeText "broker-acme-env" ''
        DESEC_TTL=900
        DESEC_PROPAGATION_TIMEOUT=1500
        LEGO_EXPERIMENTAL_NOT_FOUND_RETRY=true
      '';
      postRun = ''
        spki=$(${lib.getExe pkgs.openssl} x509 -noout -pubkey -in cert.pem | ${lib.getExe pkgs.openssl} pkey -pubin -outform DER | ${pkgs.coreutils}/bin/sha256sum)
        echo "broker-cert-issued pubkey_sha256=''${spki%% *}"
      '';
      reloadServices = [ "broker.service" ];
    };

    security.acme.certs."${hostName}.internal".reloadServices = lib.mkIf usesInternalCert [
      "broker.service"
    ];

    systemd.sockets.broker-ui = {
      description = "Approval UI of the escalation broker";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "${bridgeIp}:${toString uiPort}" ];
      socketConfig = {
        Service = "broker.service";
        FileDescriptorName = "ui";
        FreeBind = true;
      };
    };

    systemd.sockets.broker-api = lib.mkIf cfg.apiListener {
      description = "Agent and publisher API of the escalation broker";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "${bridgeIp}:${toString apiPort}" ];
      socketConfig = {
        Service = "broker.service";
        FileDescriptorName = "api";
        FreeBind = true;
      };
    };

    systemd.services.broker =
      let
        sockets = [ "broker-ui.socket" ] ++ lib.optional cfg.apiListener "broker-api.socket";
        certs = [
          "acme-${fqdn}.service"
        ]
        ++ lib.optional usesInternalCert "acme-${hostName}.internal.service";
      in
      {
        description = "Just-in-time escalation broker";
        wantedBy = [ "multi-user.target" ];
        requires = sockets;
        after = sockets ++ [ "network-online.target" ] ++ certs;
        wants = [ "network-online.target" ] ++ certs;
        restartTriggers = [
          config.environment.etc."ssl/internal-ca.crt".source
        ]
        ++ lib.optional (
          cfg.apiListener && cfg.api.clientCaFile != null
        ) config.environment.etc."broker/agent-ca.crt".source;
        unitConfig = {
          StartLimitBurst = 20;
          StartLimitIntervalSec = 300;
        };
        serviceConfig =
          mkHardened { privateUsers = false; }
          // {
            Type = "notify";
            ExecStart = "${lib.getExe pkgs.minz-broker} --config ${brokerConfig}";
            ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
            User = "broker";
            Group = "broker";
            StateDirectory = "broker";
            StateDirectoryMode = "0700";
            ProtectSystem = "strict";
            MemoryDenyWriteExecute = true;
            MemoryMax = "512M";
            TasksMax = 128;
            Restart = "on-failure";
            RestartSec = 5;
          }
          // lib.optionalAttrs usesInternalCert {
            SupplementaryGroups = [ "caddy" ];
          };
      };

    systemd.services.broker-secrets-fetch = lib.mkIf secretsOn {
      description = "Update the broker's copy of the repository that holds its secret files";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = {
        GIT_CONFIG_GLOBAL = "/dev/null";
        GIT_CONFIG_NOSYSTEM = "1";
        GIT_SSH = "${gitSsh}/bin/ssh";
        GIT_SSH_VARIANT = "ssh";
        GIT_TERMINAL_PROMPT = "0";
      };
      serviceConfig = mkHardened { privateUsers = false; } // {
        Type = "oneshot";
        User = "broker";
        Group = "broker";
        StateDirectory = "broker";
        StateDirectoryMode = "0700";
        ProtectSystem = "strict";
        MemoryDenyWriteExecute = true;
        MemoryMax = "512M";
        TasksMax = 128;
        TimeoutStartSec = 120;
        ExecStartPre = "${cfg.secrets.git} init --quiet --bare ${cfg.secrets.repo_dir}";
        ExecStart = lib.concatStringsSep " " [
          cfg.secrets.git
          "-C ${cfg.secrets.repo_dir}"
          "-c protocol.allow=never"
          "-c protocol.ssh.allow=always"
          "-c maintenance.auto=false"
          "-c gc.auto=0"
          "fetch --quiet --no-tags --no-write-fetch-head"
          repoUrl
          "+${cfg.secrets.ref}:${cfg.secrets.ref}"
        ];
      };
    };

    systemd.timers.broker-secrets-fetch = lib.mkIf secretsOn {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "5min";
      };
    };

    networking.extraHosts = "${bridgeIp}  ${fqdn}\n";
    homelab.health.probes.broker.url = "https://${fqdn}/healthz";
    homelab.drift.expectedListeners = lib.optional cfg.apiListener { port = apiPort; };

    services.openssh.openFirewall = lib.mkForce false;
    services.prometheus.exporters.node.openFirewall = lib.mkForce false;

    networking.nftables.enable = true;
    networking.firewall.extraInputRules =
      let
        dropPorts = set (
          map toString (
            [
              22
              uiPort
              nodeExporterPort
            ]
            ++ lib.optional cfg.apiListener apiPort
          )
        );
      in
      lib.concatLines (
        [
          "ip saddr { ${set adminIps} } tcp dport 22 accept"
          "ip saddr { ${set (adminIps ++ uiDeviceIps ++ [ monitorIp ])} } tcp dport ${toString uiPort} accept"
        ]
        ++ lib.optional (
          cfg.apiListener && apiSourceIps != [ ]
        ) "ip saddr { ${set apiSourceIps} } tcp dport ${toString apiPort} accept"
        ++ [
          "ip saddr ${monitorIp} tcp dport ${toString nodeExporterPort} accept"
          "ip saddr { ${topology.networks.incus_bridge.subnet}, ${topology.networks.edge.subnet} } tcp dport { ${dropPorts} } counter drop"
          "tcp dport { ${dropPorts} } counter drop"
        ]
      );

    networking.nftables.tables.broker-egress = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          meta skuid ${toString config.users.users.broker.uid} jump broker
        }
        chain broker {
          ct state established,related accept
          oifname "lo" ip daddr . meta l4proto . th dport { 127.0.0.53 . udp . 53, 127.0.0.53 . tcp . 53 } accept
          ip daddr . meta l4proto . th dport { ${
            set (
              [
                "${gatewayIp} . udp . 53"
                "${gatewayIp} . tcp . 53"
                (endpoint "authentik-oidc")
                (endpoint "services-caddy")
              ]
              ++ lib.optionals targeted (
                [
                  (endpoint "step-ca")
                  "${addressOf pkiHost} . tcp . ${toString evidencePort}"
                ]
                ++ map (name: "${addressOf name} . tcp . 22") cfg.targets
              )
              ++ lib.optional fetchesGit "${gitAddress} . tcp . 22"
            )
          } } accept
          counter reject with icmpx admin-prohibited
        }
      '';
    };

    assertions =
      let
        fw = config.networking.firewall;
        opensPorts =
          c:
          lib.any (option: c.${option} != [ ]) [
            "allowedTCPPorts"
            "allowedTCPPortRanges"
            "allowedUDPPorts"
            "allowedUDPPortRanges"
          ];
      in
      [
        {
          assertion = keyless == [ ];
          message = "${hostName}: common/ssh-host-keys.nix has no host key for ${lib.concatStringsSep ", " keyless}";
        }
        {
          assertion = !cfg.releases.enable || usable (builtins.readFile cfg.releases.signersFile);
          message = "${hostName}: homelab.broker.releases needs release keys in signersFile, one `<name> namespaces=\"git\" ssh-ed25519 <key>` per line";
        }
        {
          assertion = !cfg.releases.enable || (targeted && cfg.api.publisherKeys != [ ]);
          message = "${hostName}: homelab.broker.releases needs homelab.broker.targets and homelab.broker.api.publisherKeys";
        }
        {
          assertion = !lib.any opensPorts ([ fw ] ++ lib.attrValues fw.interfaces);
          message = "${hostName}: a module opens a firewall port to every source; add a source-limited rule to extraInputRules instead";
        }
        {
          assertion = fw.trustedInterfaces == [ "lo" ];
          message = "${hostName}: only lo may be a trusted firewall interface";
        }
        {
          assertion = config.networking.firewall.enable && fw.backend == "nftables";
          message = "${hostName}: the source limits need the nftables firewall";
        }
        {
          assertion = !cfg.apiListener || cfg.api.clientCaFile != null;
          message = "${hostName}: homelab.broker.apiListener needs homelab.broker.api.clientCaFile";
        }
        {
          assertion = !cfg.apiListener || cfg.api.identities != [ ];
          message = "${hostName}: homelab.broker.apiListener needs homelab.broker.api.identities";
        }
        {
          assertion =
            cfg.apiListener
            || (cfg.api.clientCaFile == null && cfg.api.identities == [ ] && cfg.api.publisherKeys == [ ]);
          message = "${hostName}: homelab.broker.api settings require homelab.broker.apiListener";
        }
        {
          assertion = !secretsOn || targeted;
          message = "${hostName}: homelab.broker.secrets needs homelab.broker.targets, which anchor every sealed secret";
        }
        {
          assertion = secretFilesWhere (f: !secretAllowed f.file) == [ ];
          message = "${hostName}: the broker may not hold a secret of ${
            lib.concatStringsSep ", " (secretFilesWhere (f: !secretAllowed f.file))
          }";
        }
        {
          assertion = lib.allUnique (map (f: f.file) cfg.secrets.files);
          message = "${hostName}: homelab.broker.secrets.files lists a file twice";
        }
        {
          assertion =
            secretFilesWhere (
              f:
              lib.sort lib.lessThan (map (r: r.name) f.recipients)
              != lib.sort lib.lessThan (recipientNames f.file)
            ) == [ ];
          message = "${hostName}: each secret file needs exactly the recipients of its host, minz-desktop and ${hostName}-rpc";
        }
        {
          assertion =
            secretFilesWhere (
              f:
              !lib.all (r: validRecipientKey r.key) f.recipients || !lib.allUnique (map (r: r.key) f.recipients)
            ) == [ ];
          message = "${hostName}: homelab.broker.secrets needs a different age recipient for every name";
        }
        {
          assertion =
            secretFilesWhere (
              f: !lib.all (k: validSecretKey k.name) f.keys || !lib.allUnique (map (k: k.name) f.keys)
            ) == [ ];
          message = "${hostName}: homelab.broker.secrets has an invalid or repeated key name";
        }
        {
          assertion =
            !secretsOn
            || lib.all inBrokerState [
              cfg.secrets.age_key_file
              cfg.secrets.repo_dir
            ];
          message = "${hostName}: homelab.broker.secrets keeps its age key and repository below ${brokerState}";
        }
        {
          assertion = !cfg.passkeyPolicy.enforce || lib.any (k: !(k.backup_eligible or true)) pinnedPasskeys;
          message = "${hostName}: homelab.broker.passkeyPolicy.enforce requires at least one device-bound passkey in common/broker-passkeys.nix";
        }
        {
          assertion = !cfg.leases.enable || (cfg.apiListener && cfg.unitActions != [ ]);
          message = "${hostName}: homelab.broker.leases.enable requires homelab.broker.apiListener and homelab.broker.unitActions";
        }
        {
          assertion = cfg.leases.maxDurationSeconds >= 1 && cfg.leases.maxDurationSeconds <= 1800;
          message = "${hostName}: homelab.broker.leases.maxDurationSeconds must be between 1 and 1800";
        }
        {
          assertion = cfg.leases.maxUses >= 1 && cfg.leases.maxUses <= 10;
          message = "${hostName}: homelab.broker.leases.maxUses must be between 1 and 10";
        }
      ];

    environment.persistence."/persist".directories = [
      {
        directory = "/var/lib/broker";
        user = "broker";
        group = "broker";
        mode = "0700";
      }
    ];
  };
}
