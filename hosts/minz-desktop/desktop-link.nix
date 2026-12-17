{ topology, ... }:

let
  link = import ../../common/desktop-link.nix;
  homeNix = topology.nodes.minz-home-nix-0.networks;
in
{
  boot.kernelModules = [ "wireguard" ];

  networking.wireguard.interfaces.${link.interface} = {
    ips = [ "${topology.nodes.minz-desktop.networks.mgmt.ip}/32" ];
    privateKeyFile = "/var/lib/wireguard/${link.interface}.key";
    inherit (link) mtu;
    generatePrivateKeyFile = true;
    peers = [
      {
        publicKey = link.homeNixPublicKey;
        endpoint = "${homeNix.home_lan.ip}:${toString link.port}";
        allowedIPs = [
          "${homeNix.mgmt.ip}/32"
          topology.networks.incus_bridge.subnet
        ];
        persistentKeepalive = 25;
      }
    ];
  };
}
