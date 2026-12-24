{
  config,
  fleet,
  lib,
  node,
  topology,
  ...
}:

let
  adminIps = map (name: topology.nodes.${name}.networks.mgmt.ip) (fleet.withRole "admin-client");
in
{
  config = lib.mkIf (node.networks ? mgmt) {
    services.openssh.openFirewall = false;

    networking.firewall.extraInputRules = ''
      iifname "${topology.networks.mgmt.interface}" ip saddr { ${lib.concatStringsSep ", " adminIps} } tcp dport 22 accept
    '';

    assertions = [
      {
        assertion = config.networking.firewall.backend == "nftables";
        message = "modules/nixos/admin-ssh.nix needs networking.firewall.backend = \"nftables\", or SSH over the mgmt WireGuard is closed.";
      }
      {
        assertion = !lib.elem 22 config.homelab.wireguard.fleetTCPPorts;
        message = "modules/nixos/admin-ssh.nix: TCP 22 is in homelab.wireguard.fleetTCPPorts, which opens SSH to every fleet host.";
      }
      {
        assertion = !lib.elem 22 config.networking.firewall.allowedTCPPorts;
        message = "modules/nixos/admin-ssh.nix: TCP 22 is in the global networking.firewall.allowedTCPPorts, which opens it on every interface.";
      }
    ];
  };
}
