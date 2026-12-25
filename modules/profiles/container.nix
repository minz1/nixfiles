{
  config,
  lib,
  modulesPath,
  incusGatewayIp,
  ...
}:

let
  credentialed = lib.attrNames (
    lib.filterAttrs (
      _: s:
      s.enable
      && !lib.elem (s.serviceConfig.LoadCredential or [ ]) [
        [ ]
        ""
        [ "" ]
      ]
    ) config.systemd.services
  );
in
{
  assertions = [
    {
      assertion = credentialed == [ ];
      message = "LoadCredential does not work in Incus containers, set by ${lib.concatStringsSep ", " credentialed}; force it to \"\" and read the secret from /run/secrets.";
    }
  ];

  imports = [
    (modulesPath + "/virtualisation/lxc-container.nix")
  ];

  networking.useNetworkd = true;
  networking.useDHCP = false;
  # lxc-container.nix overrides to true; reset since we use systemd-resolved.
  networking.useHostResolvConf = lib.mkForce false;

  systemd.network.networks."10-eth0" = {
    matchConfig.Name = "eth0";
    networkConfig.DHCP = "ipv4";
    linkConfig.RequiredForOnline = "routable";
  };

  services.openssh.listenAddresses = [
    {
      addr = "0.0.0.0";
      port = 22;
    }
  ];
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";

  # Impermanence UID/GID warning is a false positive for Incus-managed container roots.
  environment.persistence."/persist".enableWarnings = false;

  # lxc-container.nix disables udev; re-enable so systemd-networkd can init eth0.
  services.udev.enable = lib.mkForce true;

  # Disable wait-online to prevent 2-minute boot hangs.
  systemd.services.systemd-networkd-wait-online.enable = lib.mkForce false;

  services.timesyncd.servers = [ incusGatewayIp ];
}
