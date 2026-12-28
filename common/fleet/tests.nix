{ lib, mkFleet }:
let
  base = {
    inherit lib;
    hostDirs = [
      "hub"
      "edgevps"
      "host"
      "guest"
    ];
    topology = {
      networks = {
        mgmt = {
          type = "wireguard";
          subnet = "10.8.0.0/24";
          interface = "wg0";
          listenPort = 51820;
        };
        edge = {
          type = "wireguard";
          subnet = "10.9.0.0/24";
          interface = "wg1";
          listenPort = 51820;
        };
        incus_bridge = {
          type = "incus";
          subnet = "10.10.0.0/24";
          interface = "incusbr0";
        };
      };
      nodes = {
        desktop = {
          kind = "device";
          roles = [ "admin-client" ];
          networks.mgmt = {
            ip = "10.8.0.4";
            role = "client";
          };
        };
        hub = {
          kind = "vps";
          storage = {
            disk = "/dev/vda";
            nix_gib = 20;
          };
          networks.mgmt = {
            ip = "10.8.0.1";
            role = "server";
            endpoint = "192.0.2.1:51820";
          };
        };
        edgevps = {
          kind = "vps";
          storage = {
            disk = "/dev/vda";
            nix_gib = 20;
          };
          networks = {
            mgmt = {
              ip = "10.8.0.6";
              role = "client";
            };
            edge = {
              ip = "10.9.0.1";
              role = "server";
              endpoint = "192.0.2.2:51820";
            };
          };
        };
        host = {
          kind = "incus-host";
          storage = {
            disk = "/dev/nvme0n1";
            nix_gib = 60;
          };
          memory = {
            total_gib = 16;
            overcommit = 1.25;
            reserve_gib = 4;
          };
          networks = {
            mgmt = {
              ip = "10.8.0.5";
              role = "client";
            };
            edge = {
              ip = "10.9.0.2";
              role = "client";
            };
            incus_bridge = {
              ip = "10.10.0.1";
              role = "gateway";
            };
          };
        };
        guest = {
          kind = "incus-vm";
          incus = {
            cpus = 2;
            memory_gib = 2;
            nix_gib = 10;
            total_gib = 20;
          };
          networks.incus_bridge.ip = "10.10.0.2";
        };
      };
    };
    services =
      { config, ... }:
      {
        services.svc = {
          host = config.nodes.guest.name;
          port = 443;
        };
      };
    contracts.contracts = {
      mendarrPath = "/m";
      seerrIngestPath = "/i";
      sonarrIngestPath = "/s";
      radarrIngestPath = "/r";
      bazarrIngestPath = "/b";
      pki = {
        certLifetimeHours = 168;
        validMinDays = 6;
      };
    };
  };

  f = mkFleet base;
  withLocal = local: lib.recursiveUpdate base { contracts.contracts.localPorts = local; };
  withHosts =
    publicHosts: internalHosts:
    lib.recursiveUpdate base { contracts.contracts = { inherit publicHosts internalHosts; }; };
  withPki = pki: lib.recursiveUpdate base { contracts.contracts = { inherit pki; }; };
  evaluates = args: (builtins.tryEval (builtins.deepSeq (mkFleet args) true)).success;
  with' = patch: lib.recursiveUpdate base patch;
  withServices = extra: {
    services =
      { config, ... }:
      {
        imports = [ base.services ];
        services = extra config;
      };
  };
in
{
  unit = lib.runTests {
    testShared = {
      expr = f.addressOf "host" "guest";
      expected = "10.10.0.2";
    };
    testMgmtOverEdge = {
      expr = f.addressOf "host" "edgevps";
      expected = "10.8.0.6";
    };
    testRoutedDesktopGuest = {
      expr = f.addressOf "desktop" "guest";
      expected = "10.10.0.2";
    };
    testRoutedGuestVps = {
      expr = f.addressOf "guest" "edgevps";
      expected = "10.8.0.6";
    };
    testRoutedVpsGuest = {
      expr = f.addressOf "hub" "guest";
      expected = "10.10.0.2";
    };
    testUnknownFrom = {
      expr = f.addressOf "nixos-bootstrap" "host";
      expected = "10.8.0.5";
    };
    testEndpointsFor = {
      expr = (f.endpointsFor "hub").svc;
      expected = {
        ip = "10.10.0.2";
        port = 443;
      };
    };
    testEdgeOnlyNoRoute = {
      expr =
        (mkFleet (with' {
          topology.nodes.edgeonly = {
            kind = "device";
            networks.edge = {
              ip = "10.9.0.7";
              role = "client";
            };
          };
        })).addressOf
          "guest"
          "edgeonly";
      expected = null;
    };
    testWithRole = {
      expr = f.withRole "admin-client";
      expected = [ "desktop" ];
    };
    testFleetSourcesFor = {
      expr =
        (mkFleet (with' {
          topology.nodes.phone = {
            kind = "device";
            networks.mgmt = {
              ip = "10.8.0.2";
              role = "client";
            };
          };
        })).fleetSourcesFor
          "hub";
      expected = [
        "10.8.0.4"
        "10.8.0.6"
        "10.10.0.2"
        "10.8.0.5"
      ];
    };
    testRestrictedDevices = {
      expr =
        (mkFleet (with' {
          topology.nodes.phone = {
            kind = "device";
            allowedServices = [ "svc" ];
            allowedEndpoints = [
              {
                host = "desktop";
                port = 3773;
              }
            ];
            networks.mgmt = {
              ip = "10.8.0.2";
              role = "client";
            };
          };
          topology.nodes.tablet = {
            kind = "device";
            networks.mgmt = {
              ip = "10.8.0.3";
              role = "client";
            };
          };
        })).restrictedDevices;
      expected = [
        {
          ip = "10.8.0.2";
          endpoints = [
            {
              ip = "10.10.0.2";
              port = 443;
            }
            {
              ip = "10.8.0.4";
              port = 3773;
            }
          ];
        }
        {
          ip = "10.8.0.3";
          endpoints = [ ];
        }
      ];
    };
    testTunnelEndpoints = {
      expr = f.tunnelEndpoints;
      expected = [
        "10.8.0.1"
        "10.8.0.6"
        "10.9.0.1"
      ];
    };
    testIsolatedTunnelExcluded = {
      expr =
        (mkFleet (with' {
          topology.networks.dev = {
            type = "wireguard";
            subnet = "10.11.0.0/24";
            interface = "wg2";
            listenPort = 51821;
            isolated = true;
          };
          topology.nodes.hub.networks.dev = {
            ip = "10.11.0.1";
            role = "server";
            endpoint = "192.0.2.1:51821";
          };
          topology.nodes.phone = {
            kind = "device";
            networks.dev = {
              ip = "10.11.0.3";
              role = "client";
            };
          };
        })).tunnelEndpoints;
      expected = [
        "10.8.0.1"
        "10.8.0.6"
        "10.9.0.1"
      ];
    };
    testContracts = {
      expr =
        (mkFleet (withLocal {
          guest.x.port = 8080;
        })).contracts.localPorts.guest.x;
      expected = {
        port = 8080;
        urlBase = null;
      };
    };
    testInternalHosts = {
      expr =
        (mkFleet (
          withHosts { a = "a.example.com"; } {
            b = {
              fqdn = "b.example.com";
              host = "guest";
            };
          }
        )).contracts.internalHosts;
      expected.b = {
        acmeAccount = null;
        acmeDelegation = null;
        fqdn = "b.example.com";
        host = "guest";
      };
    };
    testInternalHostsDefault = {
      expr = f.contracts.internalHosts;
      expected = { };
    };
    testPkiContract = {
      expr = f.contracts.pki;
      expected = {
        certLifetimeHours = 168;
        validMinDays = 6;
      };
    };
    testDefaults = {
      expr = {
        inherit (f.nodes.edgevps.networks.mgmt) endpoint extraAllowedIPs;
      };
      expected = {
        endpoint = null;
        extraAllowedIPs = [ ];
      };
    };
  };

  positive =
    evaluates base
    && evaluates (withPki {
      certLifetimeHours = 145;
    })
    && evaluates (with' {
      topology.nodes.guest.incus.memory_gib = 12;
    })
    && evaluates (with' {
      topology.nodes.guest.incus.memory_gib = 8;
      topology.nodes.box = {
        kind = "incus-container";
        incus = {
          cpus = 1;
          memory_gib = 7;
          root_gib = 10;
        };
        networks.incus_bridge.ip = "10.10.0.9";
      };
      hostDirs = base.hostDirs ++ [ "box" ];
    })
    && evaluates (with' {
      topology.nodes.guest.incus = {
        memory_gib = 12;
        swap_gib = 8;
      };
      topology.nodes.parked = {
        kind = "incus-vm";
        incus = {
          cpus = 2;
          memory_gib = 14;
          nix_gib = 10;
          total_gib = 20;
          running = false;
        };
        networks.incus_bridge.ip = "10.10.0.10";
      };
      hostDirs = base.hostDirs ++ [ "parked" ];
    });

  negative = map (n: n // { failed = !(evaluates n.args); }) [
    {
      name = "service host not a node";
      args =
        base
        // withServices (_: {
          other = {
            host = "guestx";
            port = 80;
          };
        });
    }
    {
      name = "unknown role";
      args = with' { topology.nodes.guest.roles = [ "nope" ]; };
    }
    {
      name = "allowedServices names an unknown service";
      args = with' {
        topology.nodes.phone = {
          kind = "device";
          allowedServices = [ "nope" ];
        };
      };
    }
    {
      name = "allowedServices on an admin-client";
      args = with' { topology.nodes.desktop.allowedServices = [ "svc" ]; };
    }
    {
      name = "allowedServices on a server";
      args = with' { topology.nodes.guest.allowedServices = [ "svc" ]; };
    }
    {
      name = "allowedEndpoints names an unknown host";
      args = with' {
        topology.nodes.phone = {
          kind = "device";
          allowedEndpoints = [
            {
              host = "nope";
              port = 3773;
            }
          ];
        };
      };
    }
    {
      name = "allowedEndpoints on an admin-client";
      args = with' {
        topology.nodes.desktop.allowedEndpoints = [
          {
            host = "guest";
            port = 3773;
          }
        ];
      };
    }
    {
      name = "allowedEndpoints on a server";
      args = with' {
        topology.nodes.guest.allowedEndpoints = [
          {
            host = "desktop";
            port = 3773;
          }
        ];
      };
    }
    {
      name = "no admin-client";
      args = with' { topology.nodes.desktop.roles = [ ]; };
    }
    {
      name = "service port on a hostPort";
      args = base // {
        services = {
          imports = [ base.services ];
          hostPorts.node-exporter = 443;
        };
      };
    }
    {
      name = "ip outside subnet";
      args = with' { topology.nodes.guest.networks.incus_bridge.ip = "10.11.0.2"; };
    }
    {
      name = "duplicate ip";
      args = with' { topology.nodes.guest.networks.incus_bridge.ip = "10.10.0.1"; };
    }
    {
      name = "second mgmt server";
      args = with' { topology.nodes.edgevps.networks.mgmt.role = "server"; };
    }
    {
      name = "endpoint on a client";
      args = with' { topology.nodes.host.networks.mgmt.endpoint = "192.0.2.3:51820"; };
    }
    {
      name = "two services on one host:port";
      args =
        base
        // withServices (config: {
          other = {
            host = config.nodes.guest.name;
            port = 443;
          };
        });
    }
    {
      name = "persist under 4 GiB";
      args = with' {
        topology.nodes.guest.incus = {
          nix_gib = 18;
          total_gib = 20;
        };
      };
    }
    {
      name = "swap_gib exceeds root disk";
      args = with' {
        topology.nodes.guest.incus.swap_gib = 10;
      };
    }
    {
      name = "swap_gib on container";
      args = with' {
        topology.nodes.box = {
          kind = "incus-container";
          incus = {
            cpus = 1;
            memory_gib = 2;
            root_gib = 10;
            swap_gib = 4;
          };
          networks.incus_bridge.ip = "10.10.0.9";
        };
        hostDirs = base.hostDirs ++ [ "box" ];
      };
    }
    {
      name = "duplicate gpu across running guests";
      args = with' {
        topology.nodes.guest.incus.gpu = "0000:00:02.0";
        topology.nodes.box = {
          kind = "incus-container";
          incus = {
            cpus = 1;
            memory_gib = 2;
            root_gib = 10;
            gpu = "0000:00:02.0";
          };
          networks.incus_bridge.ip = "10.10.0.9";
        };
        hostDirs = base.hostDirs ++ [ "box" ];
      };
    }
    {
      name = "host dir without node";
      args = base // {
        hostDirs = base.hostDirs ++ [ "ghost" ];
      };
    }
    {
      name = "node on an unknown network";
      args = with' { topology.nodes.guest.networks.lan.ip = "192.168.0.2"; };
    }
    {
      name = "isolated wireguard with extraAllowedIPs without routeTable";
      args = with' {
        topology.networks.dev = {
          type = "wireguard";
          subnet = "10.11.0.0/24";
          interface = "wg2";
          listenPort = 51821;
          isolated = true;
        };
        topology.nodes.hub.networks.dev = {
          ip = "10.11.0.1";
          role = "server";
          endpoint = "192.0.2.1:51821";
        };
        topology.nodes.host.networks.dev = {
          ip = "10.11.0.2";
          role = "client";
          extraAllowedIPs = [ "10.10.0.16/32" ];
        };
      };
    }
    {
      name = "service hosted on a device";
      args =
        base
        // withServices (config: {
          other = {
            host = config.nodes.desktop.name;
            port = 80;
          };
        });
    }
    {
      name = "container without root_gib";
      args = with' {
        topology.nodes.box = {
          kind = "incus-container";
          incus = {
            cpus = 1;
            memory_gib = 1;
          };
          networks.incus_bridge.ip = "10.10.0.9";
        };
        hostDirs = base.hostDirs ++ [ "box" ];
      };
    }
    {
      name = "vm without total_gib";
      args = with' { topology.nodes.guest.incus.total_gib = null; };
    }
    {
      name = "vps without storage";
      args = with' { topology.nodes.hub.storage = null; };
    }
    {
      name = "wireguard network without a server";
      args = with' {
        topology.nodes.edgevps.networks.edge = {
          role = "client";
          endpoint = null;
        };
      };
    }
    {
      name = "incus host without memory";
      args = with' { topology.nodes.host.memory = null; };
    }
    {
      name = "guest memory over host minus reserve";
      args = with' { topology.nodes.guest.incus.memory_gib = 13; };
    }
    {
      name = "guest memory sum over overcommit";
      args = with' {
        topology.nodes.guest.incus.memory_gib = 8;
        topology.nodes.box = {
          kind = "incus-container";
          incus = {
            cpus = 1;
            memory_gib = 8;
            root_gib = 10;
          };
          networks.incus_bridge.ip = "10.10.0.9";
        };
        hostDirs = base.hostDirs ++ [ "box" ];
      };
    }
    {
      name = "fqdn in both publicHosts and internalHosts";
      args = withHosts { a = "a.example.com"; } {
        b = {
          fqdn = "a.example.com";
          host = "guest";
        };
      };
    }
    {
      name = "fqdn in both publicHosts and internalHosts in different case";
      args = withHosts { a = "a.example.com"; } {
        b = {
          fqdn = "A.example.com";
          host = "guest";
        };
      };
    }
    {
      name = "two internalHosts with one fqdn";
      args = withHosts { } (
        lib.genAttrs [ "b" "c" ] (_: {
          fqdn = "b.example.com";
          host = "guest";
        })
      );
    }
    {
      name = "internalHosts host is a device";
      args = withHosts { } {
        b = {
          fqdn = "b.example.com";
          host = "desktop";
        };
      };
    }
    {
      name = "internalHosts host not a node";
      args = withHosts { } {
        b = {
          fqdn = "b.example.com";
          host = "nope";
        };
      };
    }
    {
      name = "localPorts host not a node";
      args = withLocal { nope.x.port = 1; };
    }
    {
      name = "localPorts port on a service port";
      args = withLocal { guest.x.port = 443; };
    }
    {
      name = "localPorts port on a hostPort";
      args = withLocal { guest.x.port = 9100; } // {
        services = {
          imports = [ base.services ];
          hostPorts.node-exporter = 9100;
        };
      };
    }
    {
      name = "two localPorts on one port";
      args = withLocal {
        guest = {
          x.port = 8080;
          y.port = 8080;
        };
      };
    }
    {
      name = "zero certificate lifetime";
      args = withPki { certLifetimeHours = 0; };
    }
    {
      name = "zero renewal threshold";
      args = withPki { validMinDays = 0; };
    }
    {
      name = "negative renewal threshold";
      args = withPki { validMinDays = -1; };
    }
    {
      name = "renewal threshold equal to the certificate lifetime";
      args = withPki { certLifetimeHours = 144; };
    }
    {
      name = "renewal threshold over the certificate lifetime";
      args = withPki { validMinDays = 8; };
    }
    {
      name = "non-/24 subnet";
      args = with' { topology.networks.incus_bridge.subnet = "10.10.0.0/16"; };
    }
  ];
}
