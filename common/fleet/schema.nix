{ lib, hostDirs }:
{ config, ... }:
let
  inherit (lib) mkOption types;
  optStr = mkOption {
    type = types.nullOr types.str;
    default = null;
  };
  optInt =
    description:
    mkOption {
      type = types.nullOr types.int;
      default = null;
      inherit description;
    };
  flag = mkOption {
    type = types.bool;
    default = false;
  };

  network = types.submodule {
    options = {
      type = mkOption {
        type = types.enum [
          "wireguard"
          "incus"
          "lan"
        ];
      };
      subnet = mkOption { type = types.str; };
      interface = mkOption { type = types.str; };
      listenPort = mkOption {
        type = types.nullOr types.port;
        default = null;
      };
      isolated = flag;
      routeTable = optInt "Dedicated policy routing table on server nodes for an isolated WireGuard network.";
    };
  };

  membership = types.submodule {
    options = {
      ip = mkOption { type = types.str; };
      role = mkOption {
        type = types.nullOr (
          types.enum [
            "server"
            "client"
            "gateway"
          ]
        );
        default = null;
      };
      publicKey = optStr;
      endpoint = optStr;
      extraAllowedIPs = mkOption {
        type = types.listOf types.str;
        default = [ ];
      };
    };
  };

  storage = types.submodule {
    options = {
      disk = mkOption { type = types.str; };
      nix_gib = mkOption {
        type = types.int;
        description = "Size of the /nix partition in GiB.";
      };
      rustfs_disk = optStr;
      incus_disk = optStr;
    };
  };

  incus = types.submodule {
    options = {
      cpus = mkOption { type = types.int; };
      memory_gib = mkOption {
        type = types.int;
        description = "Memory limit in GiB.";
      };
      nix_gib = optInt "Size of the /nix partition in GiB (incus-vm).";
      total_gib = optInt "Size of the whole data disk in GiB; /persist gets what /nix leaves (incus-vm).";
      swap_gib = optInt "Optional swap partition size in GiB on the 10 GiB root disk (incus-vm).";
      root_gib = optInt "Root disk size in GiB (incus-container).";
      running = mkOption {
        type = types.bool;
        default = true;
      };
      gpu = optStr;
      nesting = flag;
    };
  };

  memory = types.submodule {
    options = {
      total_gib = mkOption {
        type = types.int;
        description = "Host RAM in GiB.";
      };
      overcommit = mkOption {
        type = types.number;
        description = "Sum of guest memory limits may reach total_gib times this.";
      };
      reserve_gib = mkOption {
        type = types.int;
        description = "RAM kept for the host itself (ZFS ARC included); no single guest may use it.";
      };
    };
  };

  node = types.submodule (
    { name, ... }:
    {
      options = {
        name = mkOption {
          type = types.str;
          default = name;
          readOnly = true;
        };
        kind = mkOption {
          type = types.enum [
            "vps"
            "incus-host"
            "incus-vm"
            "incus-container"
            "device"
          ];
        };
        sshUser = mkOption {
          type = types.str;
          default = "minz1";
        };
        roles = mkOption {
          type = types.listOf (
            types.enum [
              "admin-client"
              "ci-runner"
              "control-plane"
            ]
          );
          default = [ ];
        };
        allowedServices = mkOption {
          type = types.listOf (types.enum (builtins.attrNames config.services));
          default = [ ];
          description = "Services a device without the admin-client role may reach over the mgmt WireGuard; the hub drops everything else from it.";
        };
        allowedEndpoints = mkOption {
          type = types.listOf (
            types.submodule {
              options = {
                host = mkOption { type = types.enum (builtins.attrNames config.nodes); };
                port = mkOption { type = types.port; };
              };
            }
          );
          default = [ ];
          description = "Direct node:port endpoints a device without the admin-client role may reach over the mgmt WireGuard.";
        };
        hasConfig = mkOption {
          type = types.bool;
          default = builtins.elem name hostDirs;
          readOnly = true;
        };
        storage = mkOption {
          type = types.nullOr storage;
          default = null;
        };
        incus = mkOption {
          type = types.nullOr incus;
          default = null;
        };
        memory = mkOption {
          type = types.nullOr memory;
          default = null;
        };
        networks = mkOption {
          type = types.attrsOf membership;
          default = { };
        };
      };
    }
  );

  service = types.submodule {
    options = {
      host = mkOption { type = types.enum (builtins.attrNames config.nodes); };
      port = mkOption { type = types.port; };
    };
  };

  oidcClient = types.submodule {
    options = {
      clientId = mkOption { type = types.str; };
      redirectUris = mkOption { type = types.listOf types.str; };
      adminGroup = optStr;
    };
  };

  localPort = types.submodule {
    options = {
      port = mkOption { type = types.port; };
      urlBase = optStr;
    };
  };

  pki = types.submodule {
    options = {
      certLifetimeHours = mkOption {
        type = types.int;
        description = "Lifetime in hours of the certificates step-ca issues over ACME.";
      };
      validMinDays = mkOption {
        type = types.int;
        description = "Hosts renew their internal certificate once fewer than this many days remain.";
      };
    };
  };

  internalHost = types.submodule {
    options = {
      fqdn = mkOption { type = types.str; };
      host = mkOption { type = types.enum (builtins.attrNames config.nodes); };
      acmeDelegation = mkOption {
        type = types.nullOr (
          types.submodule {
            options = {
              zone = mkOption { type = types.str; };
              nameservers = mkOption { type = types.nonEmptyListOf types.str; };
              ds = mkOption {
                type = types.strMatching "[0-9]+ [0-9]+ [0-9]+ [0-9a-f]+";
                description = "DS record data: key tag, algorithm, digest type and digest.";
              };
            };
          }
        );
        default = null;
        description = "Delegated zone that answers the DNS-01 challenge for fqdn.";
      };
      acmeAccount = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "URI of the only ACME account the CAA record lets issue for fqdn; null publishes no CAA record.";
      };
    };
  };

  contracts = types.submodule {
    options = {
      publicHosts = mkOption {
        type = types.attrsOf types.str;
        default = { };
        description = "Names that resolve to the edge; tofu makes a public A record for each.";
      };
      internalHosts = mkOption {
        type = types.attrsOf internalHost;
        default = { };
        description = "Names served by one fleet host directly, never through the edge.";
      };
      oidc = mkOption {
        type = types.attrsOf oidcClient;
        default = { };
      };
      mendarrPath = mkOption { type = types.str; };
      seerrIngestPath = mkOption { type = types.str; };
      sonarrIngestPath = mkOption { type = types.str; };
      radarrIngestPath = mkOption { type = types.str; };
      bazarrIngestPath = mkOption { type = types.str; };
      pki = mkOption { type = pki; };
      localPorts = mkOption {
        type = types.attrsOf (types.attrsOf localPort);
        default = { };
      };
    };
  };
in
{
  options = {
    networks = mkOption { type = types.attrsOf network; };
    nodes = mkOption { type = types.attrsOf node; };
    services = mkOption {
      type = types.attrsOf service;
      default = { };
    };
    hostPorts = mkOption {
      type = types.attrsOf types.port;
      default = { };
    };
    contracts = mkOption {
      type = contracts;
      default = { };
    };
  };
}
