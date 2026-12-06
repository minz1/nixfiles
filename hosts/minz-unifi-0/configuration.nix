{
  lib,
  pkgs,
  node,
  topology,
  ...
}:

let
  bridgeIp = node.networks.incus_bridge.ip;
  lanIp = node.networks.home_lan.ip;
  unifiUiPort = topology.services.unifi.port;
in
{
  system.stateVersion = "25.11";

  nixpkgs.config.allowUnfreePredicate =
    pkg:
    builtins.elem (lib.getName pkg) [
      "unifi-controller"
      "mongodb-ce"
    ];

  systemd.network.networks."10-enp".matchConfig.Name = lib.mkForce "enp5s0";
  systemd.network.networks."20-lan" = {
    matchConfig.Name = "enp6s0";
    address = [ "${lanIp}/24" ];
    networkConfig = {
      IPv6AcceptRA = false;
      LinkLocalAddressing = "no";
    };
    linkConfig.RequiredForOnline = "no";
  };

  services.openssh.openFirewall = false;
  services.openssh.listenAddresses = lib.mkForce [
    {
      addr = bridgeIp;
      port = 22;
    }
  ];

  services.unifi = {
    enable = true;
    unifiPackage = pkgs.unifi;
    mongodbPackage = pkgs.mongodb-ce-8_0;
    openFirewall = false;
    initialJavaHeapSize = 512;
    maximumJavaHeapSize = 1024;
  };

  networking.firewall.interfaces.enp5s0.allowedTCPPorts = [
    22
    unifiUiPort
  ];
  networking.firewall.interfaces.enp6s0 = {
    allowedTCPPorts = [
      8080
      unifiUiPort
      6789
    ];
    allowedUDPPorts = [
      3478
      10001
    ];
  };

  environment.persistence."/persist".directories = [
    {
      directory = "/var/lib/unifi";
      user = "unifi";
      group = "unifi";
      mode = "0750";
    }
  ];

  homelab.backups.targets.unifi-data = {
    paths = [ "/var/lib/unifi/data" ];
    prepareCommand = "systemctl stop unifi.service";
    cleanupCommand = "systemctl start unifi.service";
    timerConfig = {
      OnCalendar = "*-*-* 04:00:00";
      RandomizedDelaySec = "30m";
      Persistent = true;
    };
  };
}
