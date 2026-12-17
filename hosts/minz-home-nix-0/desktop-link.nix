{
  config,
  lib,
  pkgs,
  topology,
  ...
}:

let
  link = import ../../common/desktop-link.nix;
  desktopIp = topology.nodes.minz-desktop.networks.mgmt.ip;
  lanInterface = topology.networks.home_lan.interface;
  mark = toString link.mark;
  keyFile = "/persist/var/lib/wireguard/${link.interface}.key";
in
{
  networking.wireguard.interfaces.${link.interface} = {
    ips = [ "${topology.nodes.minz-home-nix-0.networks.mgmt.ip}/32" ];
    listenPort = link.port;
    inherit (link) mtu;
    privateKeyFile = keyFile;
    table = toString link.table;
    peers = [
      {
        publicKey = link.desktopPublicKey;
        allowedIPs = [ "${desktopIp}/32" ];
      }
    ];
  };

  systemd.services."${link.interface}-keygen" = {
    wantedBy = [ "systemd-networkd.service" ];
    before = [ "systemd-networkd.service" ];
    unitConfig.ConditionPathExists = "!${keyFile}";
    serviceConfig.Type = "oneshot";
    path = [ pkgs.wireguard-tools ];
    script = ''
      umask 077
      mkdir -p "$(dirname ${keyFile})"
      wg genkey > ${keyFile}.tmp
      mv ${keyFile}.tmp ${keyFile}
    '';
  };

  systemd.network.networks."40-${link.interface}".routingPolicyRules = [
    {
      FirewallMark = link.mark;
      Table = link.table;
      Priority = 90;
    }
  ];

  networking.firewall.interfaces.${lanInterface}.allowedUDPPorts = [ link.port ];
  networking.firewall.interfaces.${link.interface}.allowedTCPPorts = [ 22 ];
  networking.firewall.extraInputRules = lib.mkIf (config.homelab.wireguard.fleetTCPPorts != [ ]) ''
    iifname "${link.interface}" ip saddr ${desktopIp} tcp dport { ${
      lib.concatMapStringsSep ", " toString config.homelab.wireguard.fleetTCPPorts
    } } accept
  '';

  networking.nftables.tables.desktop-link = {
    family = "inet";
    content = ''
      chain prerouting {
        type filter hook prerouting priority mangle - 10; policy accept;
        iifname "${link.interface}" ip saddr ${desktopIp} ct mark set ${mark}
        ct mark ${mark} meta mark set ${mark}
      }
      chain output {
        type route hook output priority mangle - 10; policy accept;
        ct mark ${mark} meta mark set ${mark}
      }
    '';
  };
}
