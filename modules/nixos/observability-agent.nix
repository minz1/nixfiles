{
  config,
  lib,
  endpoints,
  topology,
  fleet,
  node,
  mkHardened,
  ...
}:

let
  inherit (endpoints) loki;
  lokiUrl = "https://${loki.ip}:${toString loki.port}/loki/api/v1/push";
  certName = "${config.networking.hostName}.internal";
  certDir = "/var/lib/acme/${certName}";
  textfileDir = "/run/prometheus-node-exporter-textfile";
  scrapedViaMgmt =
    fleet.addressOf topology.services.loki.host config.networking.hostName
    == (node.networks.mgmt.ip or null);
in
{
  # Host-specific Alloy components go in their own environment.etc."alloy/<name>.alloy":
  # Alloy loads the whole /etc/alloy directory as one module.
  config = {
    environment.etc."node-exporter-web.yml" = {
      text = ''
        tls_server_config:
          cert_file: ${certDir}/fullchain.pem
          key_file: ${certDir}/key.pem
          client_auth_type: RequireAndVerifyClientCert
          client_ca_file: /etc/ssl/internal-ca.crt
      '';
    };

    homelab.wireguard.fleetTCPPorts = lib.mkIf scrapedViaMgmt [ topology.hostPorts.node-exporter ];

    services.prometheus.exporters.node = {
      enable = true;
      port = topology.hostPorts.node-exporter;
      openFirewall = fleet.isGuest node;
      extraFlags = [
        "--web.config.file=/etc/node-exporter-web.yml"
        # scoped to bound cardinality; restic-backups-*.timer carve-out for staleness alerting
        "--collector.systemd"
        "--collector.systemd.unit-include=(.+\\.service|restic-backups-.+\\.timer)"
      ]
      ++ lib.optional (
        !config.homelab.agentHeartbeat.enable
      ) "--collector.textfile.directory=${textfileDir}";
    };

    systemd.tmpfiles.settings."10-node-exporter-textfile".${textfileDir}.d = {
      mode = lib.mkDefault "0755";
      user = lib.mkDefault "root";
      group = lib.mkDefault "root";
    };

    # upstream's default hardening lacks AF_UNIX, silently breaking the systemd collector's dbus dial
    systemd.services.prometheus-node-exporter.serviceConfig = {
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_NETLINK"
        "AF_UNIX"
      ];
      SupplementaryGroups = [ "caddy" ];
    };
    systemd.services.prometheus-node-exporter.after = [
      "acme-${certName}.service"
    ];
    systemd.services.prometheus-node-exporter.wants = [
      "acme-${certName}.service"
    ];

    services.alloy = {
      enable = true;
      extraFlags = [ "--disable-reporting" ];
    };

    environment.etc."alloy/config.alloy" = {
      text = ''
        loki.source.journal "journal" {
          forward_to    = [loki.process.scrub.receiver]
          relabel_rules = loki.relabel.journal.rules
          labels = {
            job = "systemd-journal",
          }
        }

        loki.relabel "journal" {
          forward_to = []
          rule {
            source_labels = ["__journal__hostname"]
            target_label  = "host"
          }
          rule {
            source_labels = ["__journal__systemd_unit"]
            target_label  = "unit"
          }
          rule {
            source_labels = ["__journal__priority"]
            target_label  = "level"
          }
          // kernel messages have no _SYSTEMD_UNIT
          rule {
            source_labels = ["__journal__transport"]
            target_label  = "transport"
          }
          rule {
            source_labels = ["__journal_syslog_identifier"]
            target_label  = "syslog_identifier"
          }
        }

        loki.process "scrub" {
          forward_to = [loki.write.default.receiver]

          // query strings carry tokens; Caddy access lines keep only the path. Runs first: the api_key stage below can eat past a closing quote
          stage.replace {
            expression = `"uri":"(?:[^"?\\]|\\.)*([?](?:[^"\\]|\\.)*)"`
            replace    = ""
          }

          stage.replace {
            expression = `"Referer":\["(?:[^"?\\]|\\.)*([?](?:[^"\\]|\\.)*)"`
            replace    = ""
          }

          stage.replace {
            expression = "(?:ma_username|ma_password|apikey|api_key|passwd)=([^&[:space:]]+)"
            replace    = "REDACTED"
          }

          stage.replace {
            expression = "(eyJ[A-Za-z0-9_-]+[.]eyJ[A-Za-z0-9_-]+[.][A-Za-z0-9_-]+)"
            replace    = "REDACTED_JWT"
          }

          stage.match {
            selector = `{unit="jellyfin.service"}`
            stage.replace {
              expression = `Logging out access token "?([^"[:space:]]+)"?`
              replace    = "REDACTED"
            }
          }
        }

        loki.write "default" {
          endpoint {
            url = "${lokiUrl}"
            tls_config {
              ca_file   = "/etc/ssl/internal-ca.crt"
              cert_file = "${certDir}/fullchain.pem"
              key_file  = "${certDir}/key.pem"
            }
          }
        }
      '';
    };

    # privateUsers=false: PrivateUsers conflicts with SupplementaryGroups on DynamicUser
    systemd.services.alloy.serviceConfig = (
      # bpf: Alloy probes for eBPF at startup; SIGSYS without it even with empty CapabilityBoundingSet
      (mkHardened {
        privateUsers = false;
        extraSystemCallFilter = [
          "@chown"
          "bpf"
        ];
      })
      // {
        SupplementaryGroups = [
          "systemd-journal"
          "caddy"
        ];
      }
    );

    # mkIf guards the whole cert key to avoid spurious ACME entries on WG-only hosts;
    # node-exporter needs a reload too, or a renewal never reaches its already-running process
    security.acme.certs = {
      ${certName}.reloadServices = [
        "alloy.service"
        "prometheus-node-exporter.service"
      ];
    };

    systemd.services.alloy.after = [
      "acme-${certName}.service"
    ];
    systemd.services.alloy.wants = [
      "acme-${certName}.service"
    ];

    # DynamicUser: persist /var/lib/private/alloy, not the /var/lib/alloy symlink
    environment.persistence."/persist".directories = lib.mkIf (config.fileSystems ? "/persist") [
      {
        directory = "/var/lib/private/alloy";
        mode = "0700";
      }
    ];
  };
}
