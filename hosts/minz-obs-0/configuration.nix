{
  config,
  lib,
  pkgs,
  topology,
  fleet,
  mkHardened,
  ...
}:

let
  victoriaPort = 9090;
  lokiPort = 3100;
  lokiHttpsPort = topology.services.loki.port;
  grafanaPort = 3000;
  grafanaHttpsPort = topology.services.grafana.port;
  blackboxPort = 9115;
  adguardExporterPort = 9618;
  certDir = "/var/lib/acme/minz-obs-0.internal";
  textfileDir = "/run/prometheus-node-exporter-textfile";
  forgejoAdvisoryCheck = pkgs.writeShellApplication {
    name = "forgejo-advisory-check";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.gnused
      pkgs.jq
    ];
    runtimeEnv = {
      TEXTFILE_DIR = textfileDir;
      FORGEJO_API_URL = "https://codeberg.org/api/v1/repos/forgejo";
      FORGEJO_VERSION_URL = "https://git.minz1.com/api/v1/version";
    };
    text = builtins.readFile ../../scripts/forgejo-advisory-check.sh;
  };

  mtlsClient = {
    ca_file = "/etc/ssl/internal-ca.crt";
    cert_file = "${certDir}/fullchain.pem";
    key_file = "${certDir}/key.pem";
  };
  logSenders = import ./log-senders.nix { inherit lib topology; };
  addressesOf =
    name:
    lib.mapAttrsToList (_: net: "${net.ip}/32") (
      lib.filterAttrs (net: _: topology.networks.${net}.type != "lan") topology.nodes.${name}.networks
    );
  lokiRoute =
    {
      node,
      method,
      path,
      tenants,
    }:
    {
      match = [
        {
          method = [ method ];
          path = [ path ];
          remote_ip.ranges = addressesOf node;
          expression = ''{http.request.tls.client.subject} == "CN=${node}.internal"'';
        }
      ];
      handle = [
        {
          handler = "reverse_proxy";
          upstreams = [ { dial = "127.0.0.1:${toString lokiPort}"; } ];
          headers.request.set = {
            "Host" = [ "{http.request.host}" ];
            "X-Scope-OrgID" = [ (lib.concatStringsSep "|" tenants) ];
          };
        }
      ];
    };
  pushRoute =
    node:
    lokiRoute {
      inherit node;
      method = "POST";
      path = "/loki/api/v1/push";
      tenants = [ node ];
    };
  nixosNodes = lib.filterAttrs (_: n: n.kind != "device" && (n.incus.running or true)) topology.nodes;
  nodeExporterTargets = lib.mapAttrsToList (
    name: _: "${fleet.addressOf "minz-obs-0" name}:${toString topology.hostPorts.node-exporter}"
  ) nixosNodes;

  ph = topology.contracts.publicHosts;
  # public vhosts on the edge Caddy, probed for availability + cert expiry
  publicVhosts = [
    "https://${ph.auth}"
    "https://${ph.grafana}"
    "https://${ph.jellyfin}"
    "https://${ph.seerr}"
    "https://${ph.ntfy}"
    "https://${ph.books}"
    "https://${ph.bindery}"
    "https://${ph.admin}${topology.contracts.mendarrPath}"
    "https://${ph.arr}${topology.contracts.localPorts.minz-media-0.sonarr.urlBase}"
    "https://git.minz1.com"
  ];

  inherit (topology.contracts.internalHosts) broker;
  brokerIp = topology.nodes.${broker.host}.networks.incus_bridge.ip;

  edgePublicIp = lib.head (
    lib.splitString ":" topology.nodes.minz-vultr-nix-1.networks.edge.endpoint
  );
  blackboxHosts = pkgs.writeText "blackbox-hosts" ''
    127.0.0.1 localhost
    ::1 localhost
    ${edgePublicIp} ${ph.auth}
    ${brokerIp} ${broker.fqdn}
  '';

  blackboxConfig = pkgs.writeText "blackbox.yml" (
    builtins.toJSON {
      modules.http_2xx.prober = "http";
      modules.http_2xx.timeout = "10s";
      modules.http_2xx.http = {
        method = "GET";
        follow_redirects = true;
        preferred_ip_protocol = "ip4";
      };
      # unprivileged ICMP via net.ipv4.ping_group_range; the hardened unit has no CAP_NET_RAW
      # Forgejo's public SSH: the banner proves edge caddy-l4 -> PROXY v2 -> Forgejo works end to end
      modules.ssh_banner = {
        prober = "tcp";
        timeout = "5s";
        tcp = {
          preferred_ip_protocol = "ip4";
          query_response = [ { expect = "^SSH-2.0-"; } ];
        };
      };
      modules.icmp = {
        prober = "icmp";
        timeout = "2s";
        icmp.preferred_ip_protocol = "ip4";
      };
    }
  );
in
{
  imports = [
    ./alerting.nix
    ./broker-cert-watch.nix
    ./grafana.nix
  ];

  system.stateVersion = "25.11";

  homelab.internalCa.consumers = [
    "grafana"
    "victoriametrics"
  ];

  services.victoriametrics = {
    enable = true;
    listenAddress = ":${toString victoriaPort}";
    # aligned with Loki retention below, so a metric explains a log weeks later
    retentionPeriod = "90d";
    prometheusConfig.scrape_configs = [
      {
        job_name = "node";
        scheme = "https";
        tls_config = mtlsClient;
        static_configs = [ { targets = nodeExporterTargets; } ];
      }
      {
        job_name = "victoriametrics";
        static_configs = [ { targets = [ "127.0.0.1:${toString victoriaPort}" ]; } ];
      }
      {
        job_name = "loki";
        static_configs = [ { targets = [ "127.0.0.1:${toString lokiPort}" ]; } ];
      }
      {
        # no fleet-wide node-cert exporter: internal certs renew daily, so acme-renewal-failed fires days before one expires
        job_name = "blackbox";
        metrics_path = "/probe";
        params.module = [ "http_2xx" ];
        static_configs = [ { targets = publicVhosts ++ [ "https://${broker.fqdn}/healthz" ]; } ];
        relabel_configs = [
          {
            source_labels = [ "__address__" ];
            target_label = "__param_target";
          }
          {
            source_labels = [ "__param_target" ];
            target_label = "instance";
          }
          {
            target_label = "__address__";
            replacement = "127.0.0.1:${toString blackboxPort}";
          }
        ];
      }
      {
        job_name = "blackbox-ssh";
        metrics_path = "/probe";
        params.module = [ "ssh_banner" ];
        static_configs = [ { targets = [ "git.minz1.com:22" ]; } ];
        relabel_configs = [
          {
            source_labels = [ "__address__" ];
            target_label = "__param_target";
          }
          {
            source_labels = [ "__param_target" ];
            target_label = "instance";
          }
          {
            target_label = "__address__";
            replacement = "127.0.0.1:${toString blackboxPort}";
          }
        ];
      }
      {
        job_name = "tunnel";
        scrape_interval = "15s";
        metrics_path = "/probe";
        params.module = [ "icmp" ];
        static_configs = [ { targets = fleet.tunnelEndpoints; } ];
        relabel_configs = [
          {
            source_labels = [ "__address__" ];
            target_label = "__param_target";
          }
          {
            source_labels = [ "__param_target" ];
            target_label = "instance";
          }
          {
            target_label = "__address__";
            replacement = "127.0.0.1:${toString blackboxPort}";
          }
        ];
      }
      {
        # loopback-only; per-domain series dropped below to bound cardinality
        job_name = "adguard";
        static_configs = [ { targets = [ "127.0.0.1:${toString adguardExporterPort}" ]; } ];
        metric_relabel_configs = [
          {
            source_labels = [ "__name__" ];
            regex = "adguard_(top_queried_domains|top_blocked_domains)";
            action = "drop";
          }
        ];
      }
    ];
  };

  services.loki = {
    enable = true;
    # grafana/loki#8468: with deletion_mode disabled every query logs a failed cache-gen RPC
    package = pkgs.grafana-loki.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ./loki-cache-gen-deletion-disabled.patch ];
    });
    configuration = {
      auth_enabled = true;
      querier.multi_tenant_queries_enabled = true;
      server = {
        http_listen_address = "127.0.0.1";
        http_listen_port = lokiPort;
        grpc_listen_port = 9096;
      };
      common = {
        instance_addr = "127.0.0.1";
        path_prefix = "/var/lib/loki";
        storage.filesystem = {
          chunks_directory = "/var/lib/loki/chunks";
          rules_directory = "/var/lib/loki/rules";
        };
        replication_factor = 1;
        ring.kvstore.store = "inmemory";
      };
      schema_config.configs = [
        {
          from = "2024-01-01";
          store = "tsdb";
          object_store = "filesystem";
          schema = "v13";
          index = {
            prefix = "index_";
            period = "24h";
          };
        }
      ];
      # 90d minimum — breaches are typically discovered weeks after the fact
      limits_config = {
        retention_period = "90d";
        retention_stream = [
          {
            selector = ''{job="adguard-querylog"}'';
            priority = 1;
            period = "30d";
          }
          {
            selector = ''{host="${broker.host}", unit="acme-order-renew-${broker.fqdn}.service"}'';
            priority = 2;
            period = "120d";
          }
        ];
        # retention still runs via the compactor; this only closes the delete API
        deletion_mode = "disabled";
        # adguard-nxdomain-names groups by (client, name); the default 500 errors exactly when it should fire
        max_query_series = 5000;
      };
      compactor = {
        working_directory = "/var/lib/loki/compactor";
        retention_enabled = true;
        delete_request_store = "filesystem";
      };
      analytics.reporting_enabled = false;
    };
  };

  homelab.health.probes = {
    grafana.url = "http://127.0.0.1:${toString grafanaPort}/api/health";
    victoriametrics.url = "http://127.0.0.1:${toString victoriaPort}/health";
    loki.url = "http://127.0.0.1:${toString lokiPort}/ready";
  };

  homelab.internalProxy.servers = {
    grafana = {
      port = grafanaHttpsPort;
      clientAuth = "require";
      allowedClientNodes = [ "minz-vultr-nix-1" ];
      upstream = grafanaPort;
    };
    loki = {
      port = lokiHttpsPort;
      clientAuth = "require";
      handshakeSources = [
        topology.networks.incus_bridge.subnet
        topology.networks.mgmt.subnet
        topology.networks.edge.subnet
      ];
      upstream = null;
      routes = map pushRoute logSenders ++ [
        (lokiRoute {
          node = "minz-services-0";
          method = "GET";
          path = "/loki/api/v1/query_range";
          tenants = [
            "minz-media-0"
            "minz-services-0"
          ];
        })
        {
          handle = [
            {
              handler = "static_response";
              status_code = 403;
            }
          ];
        }
      ];
    };
    metrics-write = {
      port = topology.services.metrics-write.port;
      clientAuth = "require";
      allowedClientNodes = [ "minz-vultr-nix-1" ];
      upstream = victoriaPort;
      routes = [
        {
          match = [ { not = [ { path = [ "/api/v1/write" ]; } ]; } ];
          handle = [
            {
              handler = "static_response";
              status_code = 404;
            }
          ];
        }
        # tag every pushed series so the internet-facing edge can't write into scraped series
        {
          handle = [
            {
              handler = "rewrite";
              uri = "/api/v1/write?extra_label=pushed_by=minz-vultr-nix-1";
            }
          ];
        }
      ];
    };
  };

  security.acme.certs."minz-obs-0.internal".reloadServices = [ "grafana.service" ];

  swapDevices = [
    {
      device = "/persist/swapfile";
      size = 2048;
    }
  ];

  networking.firewall.allowedTCPPorts = [
    lokiHttpsPort
    grafanaHttpsPort
    topology.services.metrics-write.port
  ];

  homelab.drift.expectedListeners = [
    { port = victoriaPort; }
    { port = config.services.loki.configuration.server.grpc_listen_port; }
  ];

  systemd.services.loki.serviceConfig = mkHardened {
    umask = "0077";
    addressFamilies = [
      "AF_INET"
      "AF_UNIX"
    ];
  };

  systemd.services.victoriametrics.serviceConfig =
    (mkHardened {
      umask = "0077";
      privateUsers = false;
    })
    // {
      SupplementaryGroups = [ "caddy" ];
    };
  systemd.services.victoriametrics.after = [ "acme-minz-obs-0.internal.service" ];
  systemd.services.victoriametrics.wants = [ "acme-minz-obs-0.internal.service" ];

  # not an AdGuard DNS rewrite: would make resolving AdGuard depend on it being up. types.lines appends to common.nix's own entry.
  networking.extraHosts = "192.168.0.1  router.minz1.com\n";

  services.prometheus.exporters.blackbox = {
    enable = true;
    listenAddress = "127.0.0.1";
    configFile = blackboxConfig;
  };
  # umask = null: upstream's own module already sets UMask 0077, conflicts if both set it
  systemd.services.prometheus-blackbox-exporter = {
    environment.GODEBUG = "netdns=go";
    restartTriggers = [ config.environment.etc.hosts.source ];
    serviceConfig = mkHardened { umask = null; } // {
      BindReadOnlyPaths = [ "${blackboxHosts}:/etc/hosts" ];
    };
  };

  sops.secrets."adguard_exporter_env".restartUnits = [
    "adguard-exporter.service"
  ];
  sops.secrets."healthchecks_ping_url" = { };

  systemd.services.obs-deadman = {
    description = "Healthchecks.io dead-man heartbeat for minz-obs-0";
    after = [
      "network-online.target"
      "grafana.service"
      "victoriametrics.service"
      "loki.service"
    ];
    wants = [ "network-online.target" ];
    serviceConfig = mkHardened { } // {
      Type = "oneshot";
      DynamicUser = true;
      LoadCredential = [ "hc_url:${config.sops.secrets."healthchecks_ping_url".path}" ];
      TimeoutStartSec = "30s";
      ExecStart = lib.getExe (
        pkgs.writeShellApplication {
          name = "obs-deadman";
          runtimeInputs = [
            pkgs.curl
            pkgs.jq
          ];
          text = ''
            curl -fsS --max-time 5 --retry 3 --retry-delay 2 --retry-connrefused -o /dev/null "http://127.0.0.1:${toString grafanaPort}/api/health"
            curl -fsS --max-time 5 --retry 3 --retry-delay 2 --retry-connrefused --get --data-urlencode 'query=vector(1)' "http://127.0.0.1:${toString victoriaPort}/api/v1/query" \
              | jq -e '.status == "success" and (.data.result | length) == 1' >/dev/null
            curl -fsS --max-time 5 --retry 3 --retry-delay 2 --retry-connrefused -o /dev/null "http://127.0.0.1:${toString lokiPort}/ready"
            jq -Rrs 'sub("[\\r\\n]+$"; "") | "url = \(tojson)"' "$CREDENTIALS_DIRECTORY/hc_url" \
              | curl -fs --max-time 10 -o /dev/null \
                  -X POST \
                  -H 'Content-Type: application/json' \
                  --data '{"status":"ok","source":"minz-obs-0"}' \
                  --config -
          '';
        }
      );
    };
  };

  systemd.timers.obs-deadman = {
    description = "Run obs-deadman heartbeat every 2 minutes";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnActiveSec = "1min";
      OnUnitActiveSec = "2min";
      AccuracySec = "15s";
    };
  };

  systemd.services.forgejo-advisory-check = {
    description = "Export Forgejo release and security announcement status to the node exporter textfile collector";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = mkHardened { } // {
      Type = "oneshot";
      ExecStart = lib.getExe forgejoAdvisoryCheck;
      ProtectSystem = "strict";
      ReadWritePaths = [ textfileDir ];
      TimeoutStartSec = "10min";
    };
  };

  systemd.timers.forgejo-advisory-check = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "6h";
      AccuracySec = "1min";
    };
  };

  systemd.services.adguard-exporter = {
    description = "Prometheus exporter for AdGuard Home";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = mkHardened { } // {
      DynamicUser = true;
      EnvironmentFile = config.sops.secrets."adguard_exporter_env".path;
      Environment = [ "BIND_ADDR=127.0.0.1:${toString adguardExporterPort}" ];
      ExecStart = lib.getExe pkgs.adguard-exporter;
      Restart = "on-failure";
      RestartSec = "10s";
    };
  };

  environment.persistence."/persist".directories = [
    {
      directory = "/var/lib/private/victoriametrics";
      mode = "0700";
    }
    {
      directory = "/var/lib/loki";
      user = config.services.loki.user;
      group = config.services.loki.group;
      mode = "0750";
    }
    {
      directory = "/var/lib/grafana";
      user = "grafana";
      group = "grafana";
      mode = "0700";
    }
  ];
}
