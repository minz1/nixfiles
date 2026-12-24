{
  hostName,
  config,
  pkgs,
  lib,
  endpoints,
  node,
  topology,
  mkHardened,
  ...
}:

let
  pins = import ../../common/pins.nix;
  wgAddr = node.networks.mgmt.ip;
  contracts = topology.contracts;
  hosts = contracts.publicHosts;

  inherit (endpoints) authentik grafana;
  forgejo = endpoints.git;
  forgejoSsh = endpoints.git-ssh;
  publicIp = lib.head (lib.splitString ":" node.networks.edge.endpoint);
  hubPublicIp = lib.head (lib.splitString ":" topology.nodes.minz-vultr-nix-0.networks.mgmt.endpoint);
  lapiPort = endpoints.crowdsec-lapi.port;
  guestNatIp = topology.nodes.minz-home-nix-0.networks.edge.ip;
  crowdsecConfigDir = config.services.crowdsec.settings.config.config_paths.config_dir;
  crowdsecRegisterMachine = pkgs.writers.writePython3Bin "crowdsec-register-machine" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ../../scripts/crowdsec_register_machine.py);
  jellyfinApiFamilies = [
    "Items"
    "items"
    "Users"
    "UserItems"
    "useritems"
    "UserViews"
    "userviews"
    "Shows"
    "shows"
    "Videos"
    "videos"
    "Sessions"
    "SyncPlay"
    "HomeScreen"
    "JellyfinEnhanced"
    "DisplayPreferences"
    "Branding"
    "Playback"
    "MediaSegments"
    "QuickConnect"
    "LiveTv"
    "Library"
    "System"
    "Plugins"
    "user_usage_stats"
    "socket"
  ];
  jellyfinAppPaths = (pkgs.formats.yaml { }).generate "zz-homelab-jellyfin-app-paths.yaml" {
    name = "homelab/jellyfin-app-paths";
    description = "Treat Jellyfin's own API paths as static so the crawl and probing scenarios skip them";
    filter = lib.concatStringsSep " && " [
      "evt.Meta.service == 'http'"
      "evt.Meta.target_fqdn == '${hosts.jellyfin}'"
      "evt.Parsed.verb in ['GET', 'HEAD']"
      "evt.Parsed.request matches '^/(${lib.concatStringsSep "|" jellyfinApiFamilies})(/[A-Za-z0-9_-]+)*/?$'"
    ];
    statics = [
      {
        parsed = "static_ressource";
        value = "true";
      }
    ];
  };
  media = endpoints.media-caddy;
  servicesCaddy = endpoints.services-caddy;

  atm10 = import ../../common/atm10.nix;
  atm10Page = pkgs.writeTextDir "index.html" ''
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>ATM10 Ultimate download</title>
    <style>
      body { font-family: system-ui, sans-serif; max-width: 40rem; margin: 2rem auto; padding: 0 1rem; line-height: 1.5; background: #fafafa; color: #1a1a1a; }
      code { word-break: break-all; }
      a.button { display: inline-block; padding: .6rem 1rem; background: #2d6cdf; color: #fff; border-radius: .4rem; text-decoration: none; }
      @media (prefers-color-scheme: dark) { body { background: #161616; color: #e8e8e8; } }
    </style>
    </head>
    <body>
    <h1>${atm10.name}</h1>
    <p><a class="button" href="${atm10.clientZip}">Download ATM10 Ultimate ${atm10.version}</a></p>
    <p>SHA-256: <code>${atm10.clientZipSha256}</code></p>
    <h2>Install</h2>
    <ul>
      <li>Prism Launcher: Add Instance, Import, pick the zip.</li>
      <li>CurseForge app: Create Custom Profile, Import, pick the zip.</li>
      <li>Give the instance at least 10 GB of memory.</li>
    </ul>
    <p>Server address: <code>minecraft.minz1.com</code></p>
    </body>
    </html>
  '';

  maintenancePage = pkgs.writeTextDir "index.html" ''
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Temporarily unavailable</title>
    <style>
      body { font-family: system-ui, sans-serif; max-width: 40rem; margin: 4rem auto; padding: 0 1rem; line-height: 1.5; background: #fafafa; color: #1a1a1a; }
      @media (prefers-color-scheme: dark) { body { background: #161616; color: #e8e8e8; } }
    </style>
    </head>
    <body>
    <h1>Temporarily unavailable</h1>
    <p>This service is down for maintenance or cannot be reached. Please try again in a few minutes.</p>
    </body>
    </html>
  '';

  arrApps = [
    "sonarr"
    "radarr"
    "prowlarr"
    "bazarr"
  ];

  gameIp = endpoints.minecraft.ip;
  gamePort = endpoints.minecraft.port;

  # own Caddy holds :80 for its own public ACME; internal-cert ACME (lego) gets this local port instead, fronted by the :80 catch-all below
  internalAcmeHttpPort = 18080;
  velocityPort = 25565;

  velocityToml = pkgs.replaceVars ./velocity.toml {
    inherit gameIp;
    gamePort = toString gamePort;
    velocityPort = toString velocityPort;
  };

  velocityAllowlist = pkgs.callPackage ../../pkgs/velocity-allowlist { };
  velocityAllowlistFile = "/var/lib/velocity-whitelist/whitelist.json";
  velocityWhitelistPull = pkgs.writeShellApplication {
    name = "velocity-whitelist-pull";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      diffutils
      jq
    ];
    text = builtins.readFile ../../scripts/velocity-whitelist-pull.sh;
  };

  # transport block presenting this host's own internal cert as a client cert; needed for
  # every callee that now requires mTLS (Authentik, Grafana behind obs-0's Caddy).
  mkTransport =
    { clientAuth, http1 }:
    lib.optionalString (clientAuth || http1) (
      lib.concatStringsSep "\n" (
        [
          "transport http {"
          "  tls"
        ]
        ++ lib.optionals clientAuth [
          "  tls_client_auth /var/lib/acme/${hostName}.internal/cert.pem /var/lib/acme/${hostName}.internal/key.pem"
          "  tls_trust_pool file /etc/ssl/internal-ca.crt"
        ]
        ++ lib.optional http1 "  versions 1.1"
        ++ [ "}" ]
      )
      + "\n"
    );
  clientAuthTransport = mkTransport {
    clientAuth = true;
    http1 = false;
  };

  mkProxyVhost =
    {
      endpoint,
      headers ? "import security_headers",
      extra ? null,
      clientAuth ? false,
      http1 ? false,
      maintenance ? true,
    }:
    {
      extraConfig = ''
        ${headers}
        ${lib.optionalString maintenance "import maintenance_page"}
        crowdsec
        reverse_proxy https://${endpoint.ip}:${toString endpoint.port} {
          header_up Host {http.request.host}${lib.optionalString (extra != null) "\n  ${extra}"}
          ${mkTransport { inherit clientAuth http1; }}
          ${lib.optionalString maintenance "import maintenance_upstream"}
        }
      '';
    };

  # Caddy only redacts Cookie/Authorization; Jellyfin and arr tokens travel in these headers
  accessLog = ''
    output stderr
    format filter {
      wrap json
      request>headers>X-Api-Key delete
      request>headers>X-Emby-Token delete
      request>headers>X-Mediabrowser-Token delete
      request>headers>X-Emby-Authorization delete
      request>uri query {
        delete setToken
        delete accessToken
        delete token
        delete apikey
        delete api_key
      }
      resp_headers>Location delete
    }
  '';
in
{
  imports = [
    ./hardware-configuration.nix
    ./crowdsec-home-ip.nix
  ];

  # deprioritize wg0 to ensure edge traffic is isolated
  networking.wireguard.interfaces.wg0.metric = 100;

  system.stateVersion = "25.11";

  boot.kernel.sysctl = {
    "net.core.default_qdisc" = "fq";
    "net.ipv4.tcp_slow_start_after_idle" = 0;
    # Edge-only (no pasta); never set on pasta hosts due to upstream Dec 2026 short-write RTO stall bug.
    "net.ipv4.tcp_notsent_lowat" = 131072;
  };

  systemd.network.networks."20-enp1s0" = {
    matchConfig.Name = "enp1s0";
    networkConfig.DHCP = "ipv4";
    linkConfig.RequiredForOnline = "routable";
  };

  services.openssh.listenAddresses = [
    {
      addr = wgAddr;
      port = 22;
    }
  ];

  swapDevices = [
    {
      device = "/persist/swapfile";
      size = 1024;
    }
  ];

  sops.secrets.crowdsec_caddy_api_key = {
    owner = "crowdsec";
    restartUnits = [ "crowdsec.service" ];
  };

  sops.secrets.crowdsec_git_agent_password = {
    sopsFile = ../../secrets/shared/crowdsec-git-agent.yaml;
    owner = "crowdsec";
    restartUnits = [ "crowdsec-register-git-agent.service" ];
  };

  sops.secrets.minecraft_velocity_forwarding_secret.restartUnits = [ "velocity.service" ];

  sops.templates.crowdsec-caddy-env = {
    # consumed by caddy's environmentFile (the bouncer plugin), not crowdsec itself
    restartUnits = [
      "caddy.service"
    ];
    content = ''
      CROWDSEC_API_KEY=${config.sops.placeholder.crowdsec_caddy_api_key}
      ATM10_DOWNLOAD_TOKEN=${config.sops.placeholder.atm10_download_token}
    '';
    owner = "caddy";
  };

  sops.secrets.atm10_download_token.sopsFile = ../../secrets/shared/atm10.yaml;

  services.crowdsec = {
    enable = true;
    settings.config.api.server.listen_uri = "0.0.0.0:${toString lapiPort}";
    settings.config.api.server.online_client.credentials_path =
      "/var/lib/crowdsec/data/online_api_credentials.yaml";
    hub.collections = [
      "crowdsecurity/linux"
      "crowdsecurity/caddy"
      "crowdsecurity/http-cve"
      "crowdsecurity/base-http-scenarios"
    ];
    settings.acquisitions = [
      {
        source = "journalctl";
        journalctl_filter = [ "_SYSTEMD_UNIT=caddy.service" ];
        # journalctl lines carry a syslog prefix; syslog-logs strips it and hands the JSON to caddy-logs
        labels.type = "syslog";
      }
    ];
    settings.parsers.s02Enrich = [
      {
        name = "homelab/own-hosts";
        description = "Never ban the fleet's own public addresses";
        whitelist = {
          reason = "fleet host";
          ip = [
            publicIp
            hubPublicIp
          ];
        };
      }
    ];
  };

  systemd.tmpfiles.settings."10-crowdsec"."${crowdsecConfigDir}/parsers/s02-enrich/zz-homelab-jellyfin-app-paths.yaml"."L+".argument =
    toString jellyfinAppPaths;

  # the module rewrites these files via tmpfiles but never tells the running crowdsec; reload (-t, then HUP) avoids restarting caddy, which requires crowdsec
  systemd.services.crowdsec.reloadTriggers = [
    (builtins.toJSON config.services.crowdsec.settings.acquisitions)
    (builtins.toJSON config.services.crowdsec.settings.simulation)
    (builtins.toJSON config.services.crowdsec.settings.parsers)
    jellyfinAppPaths
  ];

  # the caddy bouncer's key is fixed in sops, so it is registered with that key rather than via cscli's generated one
  systemd.services.crowdsec.serviceConfig.ExecStartPre = [
    "${pkgs.writeShellScript "crowdsec-register-bouncers" ''
      cscli=/run/current-system/sw/bin/cscli
      tr=${pkgs.coreutils}/bin/tr

      $cscli bouncers delete "caddy-bouncer" 2>/dev/null || true
      $cscli bouncers add "caddy-bouncer" \
        --key "$($tr -d '[:space:]' < ${config.sops.secrets.crowdsec_caddy_api_key.path})"
    ''}"
  ];

  systemd.services.crowdsec-register-git-agent = {
    description = "Register the minz-git-0 log processor with the CrowdSec LAPI";
    after = [ "crowdsec.service" ];
    wantedBy = [ "crowdsec.service" ];
    partOf = [ "crowdsec.service" ];
    serviceConfig = mkHardened { umask = "0077"; } // {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "crowdsec";
      Group = "crowdsec";
      ExecStart = lib.escapeShellArgs [
        (lib.getExe crowdsecRegisterMachine)
        topology.nodes.minz-git-0.name
        config.sops.secrets.crowdsec_git_agent_password.path
        (lib.getExe' config.services.crowdsec.package "cscli")
      ];
      ProtectSystem = "strict";
      ReadWritePaths = [ "/var/lib/crowdsec/data" ];
      TimeoutStartSec = "2min";
    };
  };

  # on a live switch the /var/lib/crowdsec bind mount appears after tmpfiles ran; crowdsec-setup's own namespace needs data/ to exist, so this runs outside it
  systemd.services.crowdsec-data-dirs = {
    requiredBy = [ "crowdsec-setup.service" ];
    before = [ "crowdsec-setup.service" ];
    unitConfig.RequiresMountsFor = [ "/var/lib/crowdsec" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${config.systemd.package}/bin/systemd-tmpfiles --create --prefix=/var/lib/crowdsec";
    };
  };

  services.crowdsec-firewall-bouncer = {
    enable = true;
    settings.prometheus = {
      enabled = true;
      listen_addr = "127.0.0.1";
      listen_port = "60601";
    };
  };

  # CrowdSec's metrics endpoint is plain HTTP, so it stays on loopback and Alloy pushes over mTLS
  environment.etc."alloy/crowdsec.alloy".text =
    let
      certDir = "/var/lib/acme/${hostName}.internal";
      write = endpoints.metrics-write;
    in
    ''
      prometheus.scrape "crowdsec" {
        job_name   = "crowdsec"
        targets    = [{"__address__" = "127.0.0.1:6060", "instance" = "${hostName}"}]
        forward_to = [prometheus.remote_write.obs.receiver]
      }

      prometheus.scrape "crowdsec_firewall_bouncer" {
        job_name   = "crowdsec-firewall-bouncer"
        targets    = [{"__address__" = "127.0.0.1:60601", "instance" = "${hostName}"}]
        forward_to = [prometheus.remote_write.obs.receiver]
      }

      prometheus.remote_write "obs" {
        endpoint {
          url = "https://${write.ip}:${toString write.port}/api/v1/write"
          tls_config {
            ca_file   = "/etc/ssl/internal-ca.crt"
            cert_file = "${certDir}/fullchain.pem"
            key_file  = "${certDir}/key.pem"
          }
        }
      }
    '';

  # the register unit rotates the key when its file is missing; a running bouncer keeps the dead key unless restarted
  systemd.paths.crowdsec-firewall-bouncer-key = {
    wantedBy = [ "multi-user.target" ];
    before = [ "crowdsec-firewall-bouncer-register.service" ];
    pathConfig.PathChanged = "/var/lib/crowdsec-firewall-bouncer-register/api-key.cred";
  };
  systemd.services.crowdsec-firewall-bouncer-key.serviceConfig = {
    Type = "oneshot";
    ExecStart = "${config.systemd.package}/bin/systemctl try-restart crowdsec-firewall-bouncer.service";
  };

  networking.nftables.enable = true;

  # Caddy already owns :80 for its own public ACME; lego listens locally and Caddy relays the challenge
  security.acme.certs."${hostName}.internal".listenHTTP =
    "127.0.0.1:${toString internalAcmeHttpPort}";
  # step-ca validates HTTP-01 once; at boot the order must not start before Caddy relays :80
  systemd.services."acme-order-renew-${hostName}.internal".after = [ "caddy.service" ];

  services.caddy = {
    enable = true;
    email = "emerytang@gmail.com";
    openFirewall = true;

    package = (pkgs.caddy.withPlugins pins.caddyBuilds.edge).overrideAttrs (_: {
      doInstallCheck = false;
    });

    globalConfig = ''
      order crowdsec first
      # disable_redirects: lets lego own port 80 for step-ca ACME issuance
      auto_https disable_redirects

      crowdsec {
        api_url http://127.0.0.1:${toString lapiPort}
        api_key {$CROWDSEC_API_KEY}
        ticker_interval 15s
      }

      # public SSH for Forgejo; sshd itself only listens on the WG address
      layer4 {
        ${publicIp}:22 {
          route {
            proxy {
              proxy_protocol v2
              upstream ${forgejoSsh.ip}:${toString forgejoSsh.port}
            }
          }
        }
      }
    '';

    extraConfig = ''
      (security_headers) {
        header {
          Strict-Transport-Security "max-age=31536000; includeSubDomains; preload"
          X-Frame-Options "SAMEORIGIN"
          X-Content-Type-Options "nosniff"
          Referrer-Policy "strict-origin-when-cross-origin"
          -Server
        }
      }

      (browser_matcher) {
        @browser {
          header Accept *text/html*
          not header_regexp Accept (?i)text/html[^,]*;\s*q=0(\.0+)?(\s*;|\s*,|$)
          not path /api /api/* /*/api /*/api/* /application/o /application/o/*
        }
      }

      (maintenance_upstream) {
        @unavailable status 502 503 504
        handle_response @unavailable {
          import browser_matcher
          handle @browser {
            error "upstream unavailable" {rp.status_code}
          }
          handle {
            copy_response
          }
        }
      }

      (forward_auth_authentik) {
        forward_auth https://${authentik.ip}:${toString authentik.port} {
          uri /outpost.goauthentik.io/auth/caddy
          copy_headers X-authentik-username X-authentik-groups X-authentik-email X-authentik-name X-authentik-uid
          ${clientAuthTransport}
          import maintenance_upstream
        }
      }

      (maintenance_page) {
        handle_errors 502 503 504 {
          import browser_matcher
          handle @browser {
            import security_headers
            header Cache-Control no-store
            root * ${maintenancePage}
            rewrite * /index.html
            file_server
          }
        }
      }
    '';

    # every vhost logs to the journal (CrowdSec + Alloy read it); add new vhosts inside this set
    virtualHosts = lib.mapAttrs (_: v: v // { logFormat = accessLog; }) {
      ${hosts.auth} = mkProxyVhost {
        endpoint = authentik;
        clientAuth = true;
      };

      ${hosts.grafana} = mkProxyVhost {
        endpoint = grafana;
        clientAuth = true;
      };

      "git.minz1.com" = mkProxyVhost {
        endpoint = forgejo;
        clientAuth = true;
        http1 = true;
      };

      # X-Frame-Options omitted: Jellyfin uses iframes for some player views.
      ${hosts.jellyfin} = mkProxyVhost {
        endpoint = media;
        headers = ''
          header {
            Strict-Transport-Security "max-age=31536000; includeSubDomains; preload"
            X-Content-Type-Options "nosniff"
            Referrer-Policy "strict-origin-when-cross-origin"
            -Server
          }'';
        extra = "flush_interval -1";
        http1 = true;
        maintenance = false;
      };

      ${hosts.seerr} = mkProxyVhost { endpoint = media; };

      ${hosts.books} = mkProxyVhost {
        endpoint = media;
        http1 = true;
      };

      ${hosts.bindery} = mkProxyVhost { endpoint = media; };

      # routed by Host header to the ntfy route on services-0's shared Caddy instance
      ${hosts.ntfy} = mkProxyVhost {
        endpoint = servicesCaddy;
        # ntfy subscriptions are long-lived streams; without this Caddy buffers them.
        extra = "flush_interval -1";
      };

      ${hosts.admin} = {
        extraConfig = ''
          import security_headers
          import maintenance_page
          crowdsec

          handle /outpost.goauthentik.io/* {
            reverse_proxy https://${authentik.ip}:${toString authentik.port} {
              ${clientAuthTransport}
            }
          }

          handle ${contracts.mendarrPath}* {
            import forward_auth_authentik
            reverse_proxy https://${servicesCaddy.ip}:${toString servicesCaddy.port} {
              header_up Host {http.request.host}
              ${clientAuthTransport}
              import maintenance_upstream
            }
          }

          handle {
            respond "Not found" 404
          }
        '';
      };

      ${hosts.arr} = {
        extraConfig = ''
          import security_headers
          import maintenance_page
          crowdsec

          handle /outpost.goauthentik.io/* {
            reverse_proxy https://${authentik.ip}:${toString authentik.port} {
              ${clientAuthTransport}
            }
          }

          ${lib.concatMapStrings (app: ''
            handle ${contracts.localPorts.minz-media-0.${app}.urlBase or "/${app}"}* {
              import forward_auth_authentik
              reverse_proxy https://${media.ip}:${toString media.port} {
                header_up Host {http.request.host}
                import maintenance_upstream
              }
            }
          '') arrApps}

          handle {
            respond "Not found" 404
          }
        '';
      };

      ${hosts.download} = {
        extraConfig = ''
          import security_headers
          import maintenance_page
          crowdsec

          handle /outpost.goauthentik.io/* {
            reverse_proxy https://${authentik.ip}:${toString authentik.port} {
              ${clientAuthTransport}
            }
          }

          redir /atm10ultimate /atm10ultimate/ 308

          handle /atm10ultimate/ {
            import forward_auth_authentik
            root * ${atm10Page}
            rewrite * /index.html
            file_server
          }

          @atm10zip path_regexp atm10zip ^/atm10ultimate/(atm10-ultimate-([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9]+)?)-cf\.zip)$
          handle @atm10zip {
            import forward_auth_authentik
            rewrite * /${atm10.repo}/releases/download/v{re.atm10zip.2}/{re.atm10zip.1}
            reverse_proxy https://${forgejo.ip}:${toString forgejo.port} {
              header_up Host git.minz1.com
              header_up -Cookie
              header_up -X-Authentik-*
              header_up Authorization "token {env.ATM10_DOWNLOAD_TOKEN}"
              header_down -Set-Cookie
              import maintenance_upstream
              ${mkTransport {
                clientAuth = true;
                http1 = true;
              }}
            }
          }

          handle {
            respond "Not found" 404
          }
        '';
      };

      # catch-all, no Host match: relays the internal-cert ACME challenge; named vhosts above still win their own ACME via automatic HTTPS
      ":80" = {
        extraConfig = ''
          handle /.well-known/acme-challenge/* {
            reverse_proxy 127.0.0.1:${toString internalAcmeHttpPort}
          }

          handle {
            respond "Not found" 404
          }
        '';
      };
    };

    environmentFile = config.sops.templates.crowdsec-caddy-env.path;
  };

  systemd.services.caddy.after = lib.mkAfter [ "crowdsec.service" ];
  systemd.services.caddy.requires = [ "crowdsec.service" ];

  systemd.services.velocity = {
    description = "Velocity Minecraft proxy";
    after = [ "network.target" ];
    wantedBy = [ "multi-user.target" ];
    environment = {
      VELOCITY_ALLOWLIST_FILE = velocityAllowlistFile;
      VELOCITY_ALLOWLIST_READY_FILE = "/var/lib/velocity/.allowlist-ready";
    };
    serviceConfig =
      mkHardened {
        capabilityBoundingSet = [ "CAP_DAC_OVERRIDE" ];
        ambientCapabilities = [ "CAP_DAC_OVERRIDE" ];
        privateUsers = false;
      }
      // {
        DynamicUser = true;
        StateDirectory = "velocity";
        WorkingDirectory = "/var/lib/velocity";
        ExecStartPre = [
          "${pkgs.coreutils}/bin/rm -f /var/lib/velocity/.allowlist-ready"
          "${pkgs.coreutils}/bin/install -D -m 644 ${velocityAllowlist}/share/velocity-allowlist/velocity-allowlist.jar /var/lib/velocity/plugins/velocity-allowlist.jar"
          # No +: runs as DynamicUser so velocity.toml is owned by that UID and Velocity can write back for config migrations.
          "${pkgs.coreutils}/bin/install -m 644 ${velocityToml} /var/lib/velocity/velocity.toml"
          # + required: forwarding.secret is a sops path readable only by root.
          "+${pkgs.coreutils}/bin/install -m 644 ${config.sops.secrets.minecraft_velocity_forwarding_secret.path} /var/lib/velocity/forwarding.secret"
        ];
        ExecStart = "${pkgs.velocity}/bin/velocity -Dvelocity.max-known-packs=1024 -Dvelocity.max-plugin-message-payload-size=16777216";
        ExecStartPost = pkgs.writeShellScript "velocity-allowlist-ready" ''
          for _ in $(seq 1 50); do
            [ -f /var/lib/velocity/.allowlist-ready ] && exit 0
            sleep 0.5
          done
          echo "velocity-allowlist plugin failed to initialize within 25s" >&2
          exit 1
        '';
        Restart = "on-failure";
        RestartSec = "5s";
      };
  };

  users.users.velocity-whitelist = {
    isSystemUser = true;
    group = "velocity-whitelist";
  };
  users.groups.velocity-whitelist = { };

  systemd.services.velocity-whitelist-pull = {
    description = "Pull the Minecraft allowlist from game-0";
    after = [
      "network-online.target"
      "acme-${hostName}.internal.service"
    ];
    wants = [
      "network-online.target"
      "acme-${hostName}.internal.service"
    ];
    environment = {
      VELOCITY_ALLOWLIST_URL = "https://${endpoints.game-caddy.ip}:${toString endpoints.game-caddy.port}/whitelist.json";
      VELOCITY_ALLOWLIST_FILE = velocityAllowlistFile;
      VELOCITY_ALLOWLIST_CERT = "/var/lib/acme/${hostName}.internal/fullchain.pem";
      VELOCITY_ALLOWLIST_KEY = "/var/lib/acme/${hostName}.internal/key.pem";
    };
    serviceConfig =
      mkHardened {
        umask = "0022";
        privateUsers = false;
      }
      // {
        Type = "oneshot";
        User = "velocity-whitelist";
        Group = "velocity-whitelist";
        SupplementaryGroups = [ "caddy" ];
        StateDirectory = "velocity-whitelist";
        StateDirectoryMode = "0755";
        ProtectSystem = "strict";
        ExecStart = lib.getExe velocityWhitelistPull;
        TimeoutStartSec = "1min";
      };
  };

  systemd.timers.velocity-whitelist-pull = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnActiveSec = "5s";
      OnUnitInactiveSec = "1min";
      AccuracySec = "5s";
    };
  };

  # 22: Forgejo git SSH via caddy-l4 (sshd itself is WG-only; don't rely on openssh.openFirewall)
  networking.firewall.allowedTCPPorts = [
    velocityPort
    22
  ];
  homelab.drift.expectedListeners = [
    {
      address = publicIp;
      port = 22;
    }
    {
      protocol = "udp";
      port = 443;
      uid = toString config.users.users.caddy.uid;
    }
  ];
  networking.firewall.extraInputRules = lib.mkAfter ''
    iifname "${topology.networks.edge.interface}" ip saddr ${guestNatIp} tcp dport ${toString lapiPort} accept
  '';

  environment.persistence."/persist".directories = [
    {
      directory = "/var/lib/crowdsec";
      user = "crowdsec";
      group = "crowdsec";
      mode = "0750";
    }
    {
      directory = "/var/lib/crowdsec-firewall-bouncer-register";
      user = "crowdsec";
      group = "crowdsec";
      mode = "0750";
    }
    # Velocity uses DynamicUser (real state at /var/lib/private/velocity) — persisting avoids losing logs across reboots; config is re-written by ExecStartPre.
    {
      directory = "/var/lib/private/velocity";
      mode = "0700";
    }
    {
      directory = "/var/lib/velocity-whitelist";
      user = "velocity-whitelist";
      group = "velocity-whitelist";
      mode = "0755";
    }
  ];
}
