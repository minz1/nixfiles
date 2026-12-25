{
  config,
  lib,
  endpoints,
  topology,
  mkHardened,
  ...
}:

let
  victoriaPort = 9090;
  lokiPort = 3100;
  grafanaPort = 3000;
  certDir = "/var/lib/acme/minz-obs-0.internal";
  authentikHttpsPort = endpoints.authentik.port;
  ph = topology.contracts.publicHosts;
  oidc = topology.contracts.oidc.grafana;
  tenantVar = uid: "LOKI_TENANTS_${lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] uid)}";
  lokiSources.loki = {
    name = "Loki";
    tenants = import ./log-senders.nix { inherit lib topology; } ++ [ "fake" ];
  };
  lokiSources.loki-broker = {
    name = "Loki broker";
    tenants = [ topology.services.broker-ui.host ];
  };
  inherit (config.homelab.brokerAlerts) caFingerprint brokeredHosts;
  brokerHost = topology.services.broker-ui.host;
  pkiHost = topology.services.step-ca.host;
  matchSources = {
    loki-broker-mint = {
      name = "Loki broker mint";
      tenants = [
        pkiHost
        brokerHost
      ];
    };
    loki-pki = {
      name = "Loki pki";
      tenants = [ pkiHost ];
    };
  }
  // lib.listToAttrs (
    map (
      host:
      lib.nameValuePair "loki-login-${host}" {
        name = "Loki login ${host}";
        tenants = [
          brokerHost
          host
        ];
      }
    ) brokeredHosts
  );
  allSources = lokiSources // lib.optionalAttrs (caFingerprint != null) matchSources;
  lokiDatasources = lib.mapAttrsToList (uid: s: {
    inherit uid;
    inherit (s) name;
    type = "loki";
    url = "http://127.0.0.1:${toString lokiPort}";
    jsonData.httpHeaderName1 = "X-Scope-OrgID";
    secureJsonData.httpHeaderValue1 = "$__env{${tenantVar uid}}";
  }) allSources;
in
{
  services.grafana = {
    enable = true;
    settings = {
      server = {
        http_port = grafanaPort;
        domain = ph.grafana;
        root_url = "https://${ph.grafana}/";
      };
      security = {
        # $__file{} is expanded by Grafana's file provider at runtime.
        admin_password = "$__file{${config.sops.secrets.grafana_admin_password.path}}";
        secret_key = "$__file{${config.sops.secrets.grafana_secret_key.path}}";
        cookie_secure = true;
      };
      # WAL: reads don't wait on a writer's commit during home-nix-0 disk stalls.
      database.wal = true;
      metrics.enabled = false;
      analytics = {
        reporting_enabled = false;
        check_for_updates = false;
      };
      live = {
        allowed_origins = "https://${ph.grafana}";
      };
      "auth.generic_oauth" = {
        enabled = true;
        name = "Authentik";
        icon = "signin";
        client_id = oidc.clientId;
        client_secret = "$__file{${config.sops.secrets.grafana_oauth_client_secret.path}}";
        scopes = "openid email profile";
        auth_url = "https://${ph.auth}/application/o/authorize/";
        token_url = "https://${topology.services.authentik.host}.internal:${toString authentikHttpsPort}/application/o/token/";
        api_url = "https://${topology.services.authentik.host}.internal:${toString authentikHttpsPort}/application/o/userinfo/";
        role_attribute_path = "contains(groups[*], '${oidc.adminGroup}') && 'Admin' || 'Viewer'";
        allow_sign_up = true;
        tls_client_cert = "${certDir}/cert.pem";
        tls_client_key = "${certDir}/key.pem";
        tls_client_ca = "/etc/ssl/internal-ca.crt";
      };
      "auth" = {
        disable_login_form = true;
      };
      # Resend, same provider/creds pattern as authentik-0 and Seerr.
      smtp = {
        enabled = true;
        host = "smtp.resend.com:587";
        user = "resend";
        # $__file{} is expanded by Grafana's file provider at runtime.
        password = "$__file{${config.sops.secrets.grafana_smtp_password.path}}";
        from_address = "noreply@minz1.com";
      };
    };
    provision = {
      enable = true;
      dashboards.settings = {
        apiVersion = 1;
        providers = [
          {
            name = "homelab";
            options.path = ./dashboards;
          }
        ];
      };
      # uid pinned for alert rules; deleteDatasources avoids the update-path crash
      datasources.settings = {
        deleteDatasources = [
          {
            name = "Prometheus";
            orgId = 1;
          }
          {
            name = "VictoriaMetrics";
            orgId = 1;
          }
          {
            name = "Loki";
            orgId = 1;
          }
          {
            name = "Loki broker";
            orgId = 1;
          }
        ]
        ++ lib.optionals (caFingerprint != null) (
          map (s: {
            inherit (s) name;
            orgId = 1;
          }) (lib.attrValues matchSources)
        );
        datasources = [
          {
            name = "VictoriaMetrics";
            uid = "victoriametrics";
            type = "prometheus";
            url = "http://127.0.0.1:${toString victoriaPort}";
            isDefault = true;
          }
        ]
        ++ lokiDatasources;
      };
    };
  };

  # ntfy_grafana_password: plaintext, sent over HTTP Basic Auth; distinct from ntfy_grafana_password_hash on services-0, same source password
  sops.secrets =
    lib.genAttrs
      [
        "grafana_smtp_password"
        "ntfy_grafana_password"
        "grafana_admin_password"
        "grafana_secret_key"
        "grafana_oauth_client_secret"
        "discord_ops_webhook_url"
      ]
      (_: {
        owner = "grafana";
        restartUnits = [ "grafana.service" ];
      });

  sops.templates."grafana-alerting-env" = {
    restartUnits = [
      "grafana.service"
    ];
    content = ''
      NTFY_PASSWORD=${config.sops.placeholder.ntfy_grafana_password}
      DISCORD_OPS_WEBHOOK_URL=${config.sops.placeholder.discord_ops_webhook_url}
    '';
    owner = "grafana";
  };

  users.users.grafana.extraGroups = [ "caddy" ];

  systemd.services.grafana.environment = lib.mapAttrs' (
    uid: s: lib.nameValuePair (tenantVar uid) (lib.concatStringsSep "|" s.tenants)
  ) allSources;
  systemd.services.grafana.serviceConfig = mkHardened { } // {
    EnvironmentFile = config.sops.templates."grafana-alerting-env".path;
  };
  # environmentFile content changes don't restart the service on their own
}
