{
  hostName,
  endpoints,
  config,
  lib,
  topology,
  ...
}:

let
  caddyHttpsPort = topology.services.services-caddy.port;
  mendarrPort = 8081;
  ntfyPort = 2586; # module default listen-http = "127.0.0.1:2586"

  contracts = topology.contracts;
  mediaIp = topology.nodes.${topology.services.media-caddy.host}.networks.incus_bridge.ip;
  inherit (endpoints) loki;
  inherit (import ../../modules/lib/caddy.nix { inherit lib topology; }) denyUnless;
in
{
  system.stateVersion = "25.11";

  homelab.internalCa.consumers = [ "mendarr" ];

  # Go caches the TLS cert pool at startup; try-reload-or-restart triggers a full restart for services without ExecReload, which is what we need after cert renewal.
  security.acme.certs."${hostName}.internal".reloadServices = [ "mendarr.service" ];

  sops.secrets."mendarr-env".restartUnits = [
    "mendarr.service"
  ];
  sops.secrets.seerr_webhook_secret.sopsFile = ../../secrets/shared/seerr.yaml;
  sops.secrets.seerr_api_key.sopsFile = ../../secrets/shared/seerr-api.yaml;
  sops.secrets.sonarr_webhook_secret.sopsFile = ../../secrets/shared/sonarr-webhook.yaml;
  sops.secrets.radarr_webhook_secret.sopsFile = ../../secrets/shared/radarr-webhook.yaml;
  sops.secrets.bazarr_api_key.sopsFile = ../../secrets/shared/bazarr-api.yaml;
  sops.secrets.bazarr_webhook_secret.sopsFile = ../../secrets/shared/bazarr-webhook.yaml;
  sops.templates."mendarr-seerr-env" = {
    restartUnits = [ "mendarr.service" ];
    content = ''
      MENDARR_SEERR_WEBHOOK_SECRET=${config.sops.placeholder.seerr_webhook_secret}
      MENDARR_SEERR_API_KEY=${config.sops.placeholder.seerr_api_key}
      MENDARR_SONARR_WEBHOOK_SECRET=${config.sops.placeholder.sonarr_webhook_secret}
      MENDARR_RADARR_WEBHOOK_SECRET=${config.sops.placeholder.radarr_webhook_secret}
      MENDARR_BAZARR_API_KEY=${config.sops.placeholder.bazarr_api_key}
      MENDARR_BAZARR_WEBHOOK_SECRET=${config.sops.placeholder.bazarr_webhook_secret}
    '';
  };

  services.mendarr = {
    enable = true;
    # loopback only: reachable solely through Caddy's mTLS-gated admin.minz1.com route below
    addr = "127.0.0.1:${toString mendarrPort}";
    baseURL = contracts.mendarrPath;
    publicURL = "https://${contracts.publicHosts.admin}${contracts.mendarrPath}";
    environmentFile = config.sops.secrets."mendarr-env".path;

    discord = {
      guildID = "915483669219655711";
      ownerID = "162286895827648514";
    };

    llm.model = "google/gemini-3.5-flash-lite";

    decypharr.url = "https://${endpoints.decypharr-ui.ip}:${toString endpoints.decypharr-ui.port}";
    jellyfin.url = "https://${endpoints.jellyfin-api.ip}:${toString endpoints.jellyfin-api.port}";
    sonarr.url = "https://${mediaIp}/sonarr";
    radarr.url = "https://${mediaIp}/radarr";
    loki = {
      url = "https://${loki.ip}:${toString loki.port}";
      tlsCert = "/var/lib/acme/minz-services-0.internal/cert.pem";
      tlsKey = "/var/lib/acme/minz-services-0.internal/key.pem";
    };
    agent.url = "https://${endpoints.mendarr-agent.ip}:${toString endpoints.mendarr-agent.port}";
    seerr.url = "https://${mediaIp}";
    bazarr.url = "https://${mediaIp}/bazarr";
  };

  # bcrypt HASHES (from `ntfy user hash`), not plaintext — obs-0 holds the plaintext counterpart
  sops.secrets."ntfy_grafana_password_hash" = { };
  sops.secrets."ntfy_phone_password_hash" = { };
  sops.secrets."ntfy_bindery_password_hash" = { };
  sops.secrets."ntfy_dev_agents_password_hash" = { };

  sops.templates."ntfy-env" = {
    restartUnits = [
      "ntfy-sh.service"
    ];
    content = ''
      NTFY_AUTH_USERS='grafana:${config.sops.placeholder.ntfy_grafana_password_hash}:user,phone:${config.sops.placeholder.ntfy_phone_password_hash}:user,bindery:${config.sops.placeholder.ntfy_bindery_password_hash}:user,devagents:${config.sops.placeholder.ntfy_dev_agents_password_hash}:user'
      NTFY_AUTH_ACCESS='grafana:homelab-alerts:write-only,phone:homelab-alerts:read-only,bindery:books-requests:write-only,phone:books-requests:read-only,devagents:dev-agents:write-only,phone:dev-agents:read-only'
    '';
  };

  services.ntfy-sh = {
    enable = true;
    settings = {
      base-url = "https://${contracts.publicHosts.ntfy}";
      # per-visitor rate limiting; without this every request looks like it's from Caddy's loopback
      behind-proxy = true;
      # default is read-write; unset this and the topic is world-publishable once the vhost exists
      auth-default-access = "deny-all";
      # iOS can't hold a background connection; relays a poll_request (message ID + topic hash only, not content) to ntfy.sh so it can push via APNS
      upstream-base-url = "https://ntfy.sh";
    };
    environmentFile = config.sops.templates."ntfy-env".path;
  };

  homelab.health.probes.ntfy.url = "http://localhost:${toString ntfyPort}/v1/health";

  homelab.internalProxy.servers.services = {
    port = caddyHttpsPort;
    # ntfy clients don't present one; the admin route below requires it
    clientAuth = "verify_if_given";
    routes = [
      {
        # mendarr has no auth of its own (its approval endpoint gates destructive agent
        # actions), so only the edge — which enforces Authentik forward_auth — gets through
        match = [ { host = [ contracts.publicHosts.admin ]; } ];
        handle = [
          {
            handler = "subroute";
            routes = [
              (denyUnless { nodes = [ "minz-vultr-nix-1" ]; })
              {
                handle = [
                  {
                    handler = "reverse_proxy";
                    upstreams = [ { dial = "127.0.0.1:${toString mendarrPort}"; } ];
                    headers.request.set."Host" = [ "{http.request.host}" ];
                  }
                ];
              }
            ];
          }
        ];
      }
      {
        match = [
          {
            host = [ "minz-services-0.internal" ];
            path = [
              contracts.seerrIngestPath
              contracts.sonarrIngestPath
              contracts.radarrIngestPath
              contracts.bazarrIngestPath
            ];
            remote_ip.ranges = [ "${mediaIp}/32" ];
          }
        ];
        handle = [
          {
            handler = "reverse_proxy";
            upstreams = [ { dial = "127.0.0.1:${toString mendarrPort}"; } ];
            headers.request.set."Host" = [ "{http.request.host}" ];
          }
        ];
      }
      {
        # .internal alias lets Grafana publish over the bridge instead of hairpinning through the edge
        match = [
          {
            host = [
              contracts.publicHosts.ntfy
              "minz-services-0.internal"
            ];
          }
        ];
        handle = [
          {
            handler = "reverse_proxy";
            upstreams = [ { dial = "localhost:${toString ntfyPort}"; } ];
            headers.request.set."Host" = [ "{http.request.host}" ];
          }
        ];
      }
    ];
  };

  networking.firewall.allowedTCPPorts = [
    caddyHttpsPort
  ];

  systemd.services.mendarr.serviceConfig.SupplementaryGroups = [ "caddy" ];
  systemd.services.mendarr.serviceConfig.EnvironmentFile = [
    config.sops.templates."mendarr-seerr-env".path
  ];

  environment.persistence."/persist".directories = [
    {
      directory = "/var/lib/private/mendarr";
      mode = "0700";
    }
    # DynamicUser: persist /var/lib/private/ntfy-sh, not the /var/lib/ntfy-sh symlink.
    {
      directory = "/var/lib/private/ntfy-sh";
      mode = "0700";
    }
  ];

  homelab.backups.targets.services-state = {
    paths = [
      "/var/lib/private/ntfy-sh"
      "/var/lib/private/mendarr"
    ];
    prepareCommand = "systemctl stop mendarr.service ntfy-sh.service";
    cleanupCommand = "systemctl start mendarr.service ntfy-sh.service";
    timerConfig = {
      OnCalendar = "*-*-* 05:00:00";
      RandomizedDelaySec = "30m";
      Persistent = true;
    };
  };
}
