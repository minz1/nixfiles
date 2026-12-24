{
  lib,
  topology,
  fleet,
  node,
  ...
}:

let
  mediaIp = node.networks.incus_bridge.ip;
  caddyHttpsPort = topology.services.media-caddy.port;
  lp = topology.contracts.localPorts.minz-media-0;
  hosts = topology.contracts.publicHosts;
  jellyfinPort = lp.jellyfin.port;
  mendarrAgentPort = lp.mendarr-agent.port;
  seerrPort = 5055;
  sonarrPort = lp.sonarr.port;
  radarrPort = lp.radarr.port;
  prowlarrPort = lp.prowlarr.port;
  bazarrPort = 6767;
  decypharrPort = lp.decypharr.port;
  decypharrUiPort = topology.services.decypharr-ui.port;
  jellyfinApiPort = topology.services.jellyfin-api.port;
  jellyfinProxy = {
    handler = "reverse_proxy";
    upstreams = [ { dial = "127.0.0.1:${toString jellyfinPort}"; } ];
    headers.request.set = {
      Host = [ "{http.request.host}" ];
      X-Forwarded-For = [ "{http.vars.client_ip}" ];
    };
    flush_interval = -1;
  };
  mendarrAgentHttpsPort = topology.services.mendarr-agent.port;
  adminIps = map (n: topology.nodes.${n}.networks.mgmt.ip) (fleet.withRole "admin-client");
  servicesIp = topology.nodes.${topology.services.services-caddy.host}.networks.incus_bridge.ip;
  edgeIp = topology.nodes.minz-vultr-nix-1.networks.edge.ip;
  directApiSources = adminIps ++ [ servicesIp ];
  arrApps = [
    {
      name = "sonarr";
      port = sonarrPort;
    }
    {
      name = "radarr";
      port = radarrPort;
    }
    {
      name = "prowlarr";
      port = prowlarrPort;
    }
    {
      name = "bazarr";
      port = bazarrPort;
    }
  ];
  arrBase = name: lp.${name}.urlBase or "/${name}";
  arrApiPath = name: "${arrBase name}/api/*";
  arrGate = {
    match = [
      {
        host = [
          hosts.arr
          mediaIp
        ];
        path = map (app: "${arrBase app.name}*") arrApps;
        not = [
          {
            host = [ hosts.arr ];
            remote_ip.ranges = [ edgeIp ];
          }
          {
            host = [ mediaIp ];
            path = map arrApiPath [
              "sonarr"
              "radarr"
            ];
            remote_ip.ranges = directApiSources ++ [ mediaIp ];
          }
          {
            host = [ mediaIp ];
            path = [ (arrApiPath "prowlarr") ];
            remote_ip.ranges = directApiSources;
          }
          {
            host = [ mediaIp ];
            path = [ (arrApiPath "bazarr") ];
            remote_ip.ranges = [ servicesIp ];
          }
        ];
      }
      {
        host = [ mediaIp ];
        path = [ "/api/v3*" ];
        not = [ { remote_ip.ranges = directApiSources; } ];
      }
    ];
    handle = [
      {
        handler = "static_response";
        status_code = 403;
      }
    ];
  };
  booksApps = [
    {
      name = "audiobookshelf";
      host = hosts.books;
      port = lp.audiobookshelf.port;
    }
    {
      name = "bindery";
      host = hosts.bindery;
      port = lp.bindery.port;
    }
  ];
  booksRoutes = [
    {
      match = [
        {
          host = [ hosts.books ];
          path = [
            "/init"
            "/init/*"
            "/audiobookshelf/init"
            "/audiobookshelf/init/*"
          ];
        }
        {
          host = [ hosts.books ];
          path = [
            "/login"
            "/login/*"
            "/audiobookshelf/login"
            "/audiobookshelf/login/*"
          ];
          method = [ "POST" ];
        }
        {
          host = [ hosts.bindery ];
          path = [
            "/api/v1/auth/setup"
            "/api/v1/auth/setup/*"
            "/metrics"
            "/metrics/*"
          ];
        }
      ];
      handle = [
        {
          handler = "static_response";
          status_code = 403;
        }
      ];
    }
  ]
  ++ lib.concatMap (app: [
    {
      match = [
        {
          host = [ app.host ];
          file = {
            root = "/run/books-ready";
            try_files = [ "/${app.name}" ];
          };
        }
      ];
      handle = [
        {
          handler = "reverse_proxy";
          upstreams = [ { dial = "127.0.0.1:${toString app.port}"; } ];
          headers.request.set.Host = [ "{http.request.host}" ];
          flush_interval = -1;
        }
      ];
    }
    {
      match = [ { host = [ app.host ]; } ];
      handle = [
        {
          handler = "static_response";
          status_code = 503;
        }
      ];
    }
  ]) booksApps;
in
{
  homelab.internalProxy.servers =
    lib.mapAttrs
      (_: proxy: {
        inherit (proxy) port;
        routes = [
          {
            handle = [
              {
                handler = "reverse_proxy";
                upstreams = [ { dial = "127.0.0.1:${toString proxy.upstream}"; } ];
                flush_interval = -1;
              }
            ];
          }
        ];
      })
      {
        decypharr-ui = {
          port = decypharrUiPort;
          upstream = decypharrPort;
        };
        jellyfin-api = {
          port = jellyfinApiPort;
          upstream = jellyfinPort;
        };
        mendarr-agent = {
          port = mendarrAgentHttpsPort;
          upstream = mendarrAgentPort;
        };
      }
    // {
      main = {
        port = caddyHttpsPort;
        routes = [
          # Nix store files are dated 1970, so without this browsers cache /web/ for years.
          {
            match = [
              {
                host = [ hosts.jellyfin ];
                path = [ "/web/*" ];
              }
            ];
            handle = [
              (lib.recursiveUpdate jellyfinProxy { headers.response.set."Cache-Control" = [ "no-cache" ]; })
            ];
          }
          {
            match = [ { host = [ hosts.jellyfin ]; } ];
            handle = [ jellyfinProxy ];
          }
          # Path-specific routes before the seerr catch-all; mediaIp allows direct WireGuard access (e.g. from the Tofu runner at https://10.10.0.7/sonarr).
        ]
        ++ booksRoutes
        ++ [ arrGate ]
        ++ map (app: {
          match = [
            {
              host = [
                hosts.arr
                mediaIp
              ];
              path = [ "${arrBase app.name}*" ];
            }
          ];
          handle = [
            {
              handler = "reverse_proxy";
              upstreams = [ { dial = "127.0.0.1:${toString app.port}"; } ];
            }
          ];
        }) arrApps
        ++ [
          # radarr v2.3.5 strips base path from provider URL, producing bare /api/v3/* requests
          {
            match = [
              {
                host = [ mediaIp ];
                path = [ "/api/v3*" ];
              }
            ];
            handle = [
              {
                handler = "reverse_proxy";
                upstreams = [ { dial = "127.0.0.1:${toString radarrPort}"; } ];
              }
            ];
          }
          # catch-all; must follow path routes so /sonarr*, /radarr* etc. don't land here
          {
            match = [
              {
                host = [
                  hosts.seerr
                  mediaIp
                ];
              }
            ];
            handle = [
              {
                handler = "reverse_proxy";
                upstreams = [ { dial = "127.0.0.1:${toString seerrPort}"; } ];
              }
            ];
          }
        ];
      };
    };

  services.caddy.settings.apps.http.servers.main.trusted_proxies = {
    source = "static";
    ranges = [ "${edgeIp}/32" ];
  };

  networking.firewall.allowedTCPPorts = [
    caddyHttpsPort
  ];

  homelab.drift.expectedListeners = [ { port = seerrPort; } ];

  networking.firewall.extraCommands =
    lib.concatMapStrings (
      ip: "iptables -A nixos-fw -s ${ip} -p tcp --dport ${toString decypharrUiPort} -j nixos-fw-accept\n"
    ) adminIps
    + ''
      iptables -A nixos-fw -s ${servicesIp} -p tcp --dport ${toString decypharrUiPort} -j nixos-fw-accept
      iptables -A nixos-fw -s ${servicesIp} -p tcp --dport ${toString jellyfinApiPort} -j nixos-fw-accept
      iptables -A nixos-fw -s ${servicesIp} -p tcp --dport ${toString mendarrAgentHttpsPort} -j nixos-fw-accept
    '';
}
