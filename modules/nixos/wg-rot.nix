{
  config,
  lib,
  pkgs,
  topology,
  ...
}:

let
  interface = "wg-rot";
  port = 51823;
  keyFile = "/persist/var/lib/wireguard/${interface}.key";
  publicIpOf =
    name: network: lib.head (lib.splitString ":" topology.nodes.${name}.networks.${network}.endpoint);

  nodes = {
    minz-home-nix-0 = {
      ip = "10.99.0.5";
      publicKey = "6rgLvfJ63aCe8XXbMhW6MROjryKzwK4cCBTU6vYd608=";
    };
    minz-vultr-nix-0 = {
      ip = "10.99.0.1";
      publicKey = "84VjGk9ZqCRcbvYbRS6V6463822qsbHXehqOQcAKHEU=";
      publicIp = publicIpOf "minz-vultr-nix-0" "mgmt";
    };
    minz-vultr-nix-1 = {
      ip = "10.99.0.2";
      publicKey = "tYBxcW6MDJoXJPh71/Z093uMJUVigJMpht6z3IL/8Rc=";
      publicIp = publicIpOf "minz-vultr-nix-1" "edge";
    };
  };

  me = nodes.${config.networking.hostName};
  client = nodes.minz-home-nix-0;
  isServer = me ? publicIp;
  peers = if isServer then [ client ] else lib.filter (n: n ? publicIp) (lib.attrValues nodes);

  peerArgs =
    peer:
    [
      "peer"
      peer.publicKey
      "allowed-ips"
      "${peer.ip}/32"
    ]
    ++ lib.optionals (peer ? publicIp) [
      "endpoint"
      "${peer.publicIp}:${toString port}"
      "persistent-keepalive"
      "25"
    ];

  wgArgs = [
    "private-key"
    keyFile
  ]
  ++ lib.optionals isServer [
    "listen-port"
    (toString port)
  ]
  ++ lib.concatMap peerArgs peers;

  sshRule = "ip saddr ${client.ip} ip daddr ${me.ip} tcp dport 22 accept";
in
{
  config = lib.mkMerge [
    {
      systemd.services.${interface} = {
        description = "Standalone WireGuard rescue tunnel, independent of systemd-networkd";
        wantedBy = [ "multi-user.target" ];
        after = [ "nftables.service" ];
        unitConfig.RequiresMountsFor = [ (dirOf keyFile) ];
        restartIfChanged = false;
        path = [
          pkgs.iproute2
          pkgs.wireguard-tools
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          Restart = "on-failure";
          RestartSec = 5;
          TimeoutStartSec = "30s";
        };
        script = ''
          ip link add dev ${interface} type wireguard
          wg set ${interface} ${lib.escapeShellArgs wgArgs}
          ip address add ${me.ip}/24 dev ${interface}
          ip link set dev ${interface} up
        '';
        postStop = ''
          ip link delete dev ${interface} 2>/dev/null || true
        '';
      };

      systemd.network.networks."05-${interface}" = {
        matchConfig.Name = interface;
        linkConfig.Unmanaged = true;
      };

      networking.nftables.tables.${interface} = {
        family = "inet";
        content = ''
          chain input {
            type filter hook input priority filter - 5; policy accept;
            iifname "${interface}" jump from_rot
            iifname != "lo" ip daddr ${me.ip} drop
          }
          chain from_rot {
            ct state established,related accept
            icmp type echo-request accept
            ${lib.optionalString isServer sshRule}
            drop
          }
          chain forward {
            type filter hook forward priority filter - 10; policy accept;
            iifname "${interface}" drop
            oifname "${interface}" drop
          }
        '';
      };
    }
    (lib.mkIf isServer {
      networking.firewall.allowedUDPPorts = [ port ];
      networking.firewall.extraInputRules = ''
        iifname "${interface}" ${sshRule}
      '';

      services.openssh.listenAddresses = [
        {
          addr = me.ip;
          port = 22;
        }
      ];
      systemd.services.sshd = {
        after = [ "${interface}.service" ];
        wants = [ "${interface}.service" ];
      };
    })
    (lib.mkIf (!isServer) {
      services.openssh.extraConfig = ''
        Match User minz1
          AllowTcpForwarding local
          PermitOpen ${lib.concatMapStringsSep " " (p: "${p.ip}:22") peers}
      '';
    })
  ];
}
