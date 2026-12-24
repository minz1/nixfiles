{
  config,
  pkgs,
  lib,
  authentik-nix,
  topology,
  fleet,
  mkHardened,
  ...
}:

let
  pins = import ../../common/pins.nix;
  authentikPort = 9000;
  adminRanges = map (n: "${topology.nodes.${n}.networks.mgmt.ip}/32") (fleet.withRole "admin-client");
  edgeServer = lib.findFirst (n: (n.networks.edge.role or null) == "server") null (
    lib.attrValues topology.nodes
  );
  authentikHttpsPort = topology.services.authentik.port;
  oidcPort = topology.services.authentik-oidc.port;
  oidcBackchannelApps =
    (map (app: topology.contracts.oidc.${app}.clientId) [
      "opkssh"
      "audiobookshelf"
      "bindery"
      "broker"
    ])
    ++ [ "forgejo" ];
  oidcBackchannelPaths =
    lib.concatMap (slug: [
      "/application/o/${slug}/.well-known/openid-configuration"
      "/application/o/${slug}/jwks/"
    ]) oidcBackchannelApps
    ++ [
      "/application/o/token/"
      "/application/o/userinfo/"
    ];
  ldapPort = 3389;
  ldapTlsPort = topology.services.authentik-ldaps.port;
  # +1: Caddy owns the external ports; outpost listeners must not conflict
  authentikBuiltinHttpsPort = authentikHttpsPort + 1;
  ldapOutpostTlsPort = ldapTlsPort + 1;
in
{
  imports = [
    authentik-nix.nixosModules.default
  ];

  system.stateVersion = "25.11";

  homelab.opkssh.enable = false;

  sops.secrets.authentik_env.restartUnits = [
    "authentik.service"
    "authentik-worker.service"
  ];
  sops.secrets.authentik_ldap_token = { };

  sops.templates.authentik-ldap-env = {
    restartUnits = [
      "authentik-ldap.service"
    ];
    content = ''
      AUTHENTIK_HOST=http://localhost:${toString authentikPort}
      AUTHENTIK_INSECURE=false
      AUTHENTIK_TOKEN=${config.sops.placeholder.authentik_ldap_token}
      AUTHENTIK_LISTEN__LDAPS=127.0.0.1:${toString ldapOutpostTlsPort}
    '';
  };

  services.postgresql.package = pkgs.postgresql_18;

  services.authentik = {
    enable = true;
    environmentFile = config.sops.secrets.authentik_env.path;
    settings = {
      disable_startup_analytics = true;
      avatars = "none";
      email = {
        host = "smtp.resend.com";
        port = 587;
        username = "resend";
        use_tls = true;
        use_ssl = false;
        from = "noreply@minz1.com";
      };
    };
  };

  systemd.services.authentik.environment.AUTHENTIK_LISTEN__HTTPS =
    "127.0.0.1:${toString authentikBuiltinHttpsPort}";
  systemd.services.caddy.after = lib.mkAfter [ "authentik-ldap.service" ];

  services.authentik-ldap = {
    enable = true;
    environmentFile = config.sops.templates.authentik-ldap-env.path;
  };

  homelab.drift.expectedListeners = [
    { port = ldapPort; }
    { port = authentikPort; }
    { port = 9300; }
  ];

  homelab.health.probes.authentik.url = "http://127.0.0.1:${toString authentikPort}/-/health/live/";

  homelab.internalProxy.servers.authentik = {
    port = authentikHttpsPort;
    clientAuth = "require";
    allowedClientNodes = [
      edgeServer.name
      "minz-obs-0"
      "minz-game-0"
    ];
    # admin clients only: Tofu's authentik provider can't present a client cert. The rest of
    # the mgmt subnet (both Vultr hosts, unmanaged devices) goes through mTLS like everyone else.
    allowedSources = adminRanges;
    routes = [
      {
        # preserve X-Forwarded-Host from edge Caddy when present; overwriting it
        # breaks outpost proxy provider matching. Only applies when the caller
        # actually set one — see below for direct/server-to-server callers.
        match = [ { header.X-Forwarded-Host = [ "*" ]; } ];
        handle = [
          {
            handler = "reverse_proxy";
            upstreams = [ { dial = "localhost:${toString authentikPort}"; } ];
            headers.request.set."X-Forwarded-Host" = [ "{http.request.header.X-Forwarded-Host}" ];
          }
        ];
      }
      {
        # direct/server-to-server callers (Grafana's OIDC token exchange, mTLS
        # clients) send no X-Forwarded-Host at all; don't force it to empty
        # here — Caddy's own reverse_proxy default (the real incoming Host)
        # is correct, and forcing empty makes Authentik 404 the request.
        handle = [
          {
            handler = "reverse_proxy";
            upstreams = [ { dial = "localhost:${toString authentikPort}"; } ];
          }
        ];
      }
    ];
  };

  security.acme.certs."minz-authentik-0.internal" = {
    extraDomainNames = [ topology.contracts.publicHosts.auth ];
    extraLegoFlags = [ "--enable-cn" ];
  };

  homelab.internalProxy.servers.authentik-oidc = {
    port = oidcPort;
    clientAuth = "none";
    handshakeSources = [
      topology.networks.incus_bridge.subnet
      topology.networks.mgmt.subnet
      topology.networks.edge.subnet
    ];
    routes = [
      {
        match = [
          {
            host = [ topology.contracts.publicHosts.auth ];
            expression = "{http.request.uri.path} in ${builtins.toJSON oidcBackchannelPaths}";
          }
        ];
        handle = [
          {
            handler = "reverse_proxy";
            upstreams = [ { dial = "localhost:${toString authentikPort}"; } ];
            headers.request.set."Host" = [ "{http.request.host}" ];
          }
        ];
        terminal = true;
      }
      {
        handle = [
          {
            handler = "static_response";
            status_code = 404;
          }
        ];
      }
    ];
  };

  services.caddy = {
    enable = true;
    package = pkgs.caddy.withPlugins pins.caddyBuilds.authentik;

    settings.apps = {
      # the edge Caddy sets X-Forwarded-For from the real peer; without this every public client is the edge's IP
      http.servers.authentik.trusted_proxies = {
        source = "static";
        ranges = [ "${edgeServer.networks.edge.ip}/32" ];
      };
      layer4 = {
        servers = {
          ldaps = {
            listen = [ "0.0.0.0:${toString ldapTlsPort}" ];
            routes = [
              {
                handle = [
                  { handler = "tls"; }
                  {
                    handler = "proxy";
                    upstreams = [ { dial = [ "localhost:${toString ldapPort}" ]; } ];
                  }
                ];
              }
            ];
          };
        };
      };
    };
  };

  swapDevices = [
    {
      device = "/persist/swapfile";
      size = 2048;
    }
  ];

  networking.firewall.allowedTCPPorts = [
    authentikHttpsPort
    oidcPort
    ldapTlsPort
  ];

  # authentik's own cert-discovery watcher (unrelated to our step-ca certs) defaults to
  # /certs, a Docker-image convention; missing here, it throws a "critical"-level
  # FileNotFoundError in authentik-worker on every boot. Create the empty dir so it starts.
  systemd.tmpfiles.rules = [ "d /certs 0755 root root -" ];

  systemd.services.authentik.serviceConfig = mkHardened {
    privateUsers = false;
    extraSystemCallFilter = [ "@chown" ];
  };

  systemd.services.authentik-worker.serviceConfig = mkHardened {
    privateUsers = false;
    extraSystemCallFilter = [ "@chown" ];
  };

  # bpf: authentik-ldap (Go binary) probes for eBPF at startup
  systemd.services.authentik-ldap.serviceConfig = mkHardened {
    extraSystemCallFilter = [
      "@chown"
      "bpf"
    ];
  };

  homelab.backups.targets.authentik-db = {
    paths = [ "/var/backup/authentik-db.sql" ];
    wants = [ "postgresql.service" ];
    prepareCommand = ''
      mkdir -p /var/backup
      ${pkgs.util-linux}/bin/setpriv --reuid postgres --regid postgres --init-groups -- ${config.services.postgresql.package}/bin/pg_dumpall --clean --if-exists > /var/backup/authentik-db.sql
    '';
    extraCapabilities = [
      "CAP_SETUID"
      "CAP_SETGID"
    ];
    extraSystemCallFilter = [
      "setuid"
      "setgid"
      "setresuid"
      "setresgid"
      "setreuid"
      "setregid"
      "setgroups"
      "setfsuid"
      "setfsgid"
      "capset"
    ];
  };

  environment.persistence."/persist".directories = [
    {
      directory = "/var/lib/private/authentik";
      mode = "0700";
    }
    {
      directory = "/var/lib/postgresql";
      user = "postgres";
      group = "postgres";
      mode = "0750";
    }
  ];
}
