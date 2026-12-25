{
  brokerConfig,
  dummySecret,
  labctl,
  labTopology,
  lib,
  pkgs,
}:
let
  inherit (labTopology)
    addresses
    attachments
    interfaces
    subnets
    vlans
    ;
  edgeTable = 100;
  password = pkgs.writeText "lab-password" dummySecret;
  server = command: {
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig.ExecStart = command;
    serviceConfig.Restart = "on-failure";
    startLimitIntervalSec = 0;
  };

  fromPhone = {
    boot.kernel.sysctl."net.ipv4.conf.all.rp_filter" = 2;
    systemd.network.networks."10-incus_bridge".routes = [
      {
        Destination = "${addresses.broker}/32";
        PreferredSource = addresses.phone;
        Scope = "link";
      }
    ];
  };

  base = roles: {
    networking = {
      useNetworkd = true;
      useDHCP = false;
      firewall.enable = false;
      extraHosts = lib.mkForce labTopology.hostTable;
    };
    services.timesyncd.enable = lib.mkForce false;
    environment.systemPackages = [ labctl ];
    virtualisation.memorySize = lib.mkDefault 512;
    virtualisation.cores = 2;
    virtualisation.interfaces = lib.mapAttrs' (
      network: _:
      lib.nameValuePair interfaces.${network} {
        vlan = vlans.${network};
        assignIP = false;
      }
    ) (lib.foldl' lib.recursiveUpdate { } roles);
    systemd.network.wait-online.enable = false;
    systemd.network.networks = {
      "05-lab-eth0" = {
        matchConfig.Name = "eth0";
        linkConfig.Unmanaged = true;
      };
    }
    // lib.mapAttrs' (
      network: found:
      lib.nameValuePair "10-${network}" {
        matchConfig.Name = interfaces.${network};
        address = lib.concatLists found;
        networkConfig = {
          IPv6AcceptRA = false;
          LinkLocalAddressing = "no";
        };
      }
    ) (lib.zipAttrs roles);
  };
in
{
  gateway = {
    imports = [ (base [ attachments.gateway ]) ];
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
    systemd.network.networks."10-edge".routes = [
      {
        Destination = "${addresses.edgePublic}/32";
        Scope = "link";
      }
    ];
    networking.nftables = {
      enable = true;
      tables.lab-nat = {
        family = "ip";
        content = ''
          chain postrouting {
            type nat hook postrouting priority srcnat; policy accept;
            ip saddr ${subnets.incus_bridge} oifname { "${interfaces.mgmt}", "${interfaces.edge}" } masquerade
          }
        '';
      };
    };
  };

  clients = {
    imports = [ (base [ attachments.clients ]) ];
    boot.kernel.sysctl."net.ipv4.conf.all.rp_filter" = 2;
    systemd.network.networks."10-mgmt".routes = [
      {
        Destination = subnets.incus_bridge;
        Gateway = addresses.gatewayMgmt;
      }
    ];
    systemd.network.networks."10-edge" = {
      routes = [
        {
          Destination = subnets.incus_bridge;
          Gateway = addresses.gatewayEdge;
          Table = edgeTable;
        }
      ];
      routingPolicyRules =
        map
          (address: {
            From = "${address}/32";
            Table = edgeTable;
            Priority = edgeTable;
          })
          [
            addresses.edgeTunnel
            addresses.edgePublic
          ];
    };
  };

  stub = {
    imports = [ (base [ attachments.services ]) ];
    systemd.network.networks."10-incus_bridge".routes = [ { Gateway = addresses.gateway; } ];
  };

  direct.imports = [
    (base [ attachments.direct ])
    fromPhone
  ];

  everything.imports = [
    (base [
      attachments.direct
      attachments.services
    ])
    fromPhone
  ];

  standIns = {
    systemd.services.idp = server (
      pkgs.writeShellScript "lab-idp" ''
        subject=$(${lib.getExe pkgs.jq} -er .oidc.subject ${brokerConfig})
        exec ${lib.getExe labctl} idp --client-secret-file ${password} --subject "$subject"
      ''
    );
    systemd.services.ntfy = server "${lib.getExe labctl} ntfy --password-file ${password}";
  };

  listening = streams: {
    systemd.sockets.lab-open = {
      wantedBy = [ "sockets.target" ];
      listenStreams = streams;
      socketConfig = {
        Accept = true;
        FreeBind = true;
      };
    };
    systemd.services."lab-open@".serviceConfig = {
      ExecStart = "-${pkgs.coreutils}/bin/echo open";
      StandardOutput = "socket";
    };
  };
}
