{
  config,
  lib,
  pkgs,
  topology,
  mkHardened,
  ...
}:

let
  readerUnit = "crowdsec-read-home-endpoint";
  syncUnit = "crowdsec-sync-home-ip";
  endpointsDir = "/run/${readerUnit}";
  endpointsFile = "${endpointsDir}/endpoints";
  syncHomeIp = pkgs.writers.writePython3Bin syncUnit {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ../../scripts/crowdsec_sync_home_ip.py);
  readEndpoints = pkgs.writeShellScript readerUnit ''
    set -euo pipefail
    umask 0027
    tmp="$(${lib.getExe' pkgs.coreutils "mktemp"} "${endpointsDir}/.endpoints.XXXXXX")"
    trap '${lib.getExe' pkgs.coreutils "rm"} -f "$tmp"' EXIT
    ${lib.getExe' pkgs.wireguard-tools "wg"} show ${topology.networks.edge.interface} endpoints > "$tmp"
    ${lib.getExe' pkgs.coreutils "chmod"} 0640 "$tmp"
    ${lib.getExe' pkgs.coreutils "mv"} -f "$tmp" "${endpointsFile}"
    trap - EXIT
  '';
in
{
  systemd.services.${readerUnit} = {
    description = "Read the home peer endpoint from the edge WireGuard interface";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig =
      mkHardened {
        umask = "0027";
        capabilityBoundingSet = [ "CAP_NET_ADMIN" ];
        ambientCapabilities = [ "CAP_NET_ADMIN" ];
        privateUsers = false;
        addressFamilies = [ "AF_NETLINK" ];
      }
      // {
        Type = "oneshot";
        User = "root";
        Group = "crowdsec";
        RuntimeDirectory = readerUnit;
        RuntimeDirectoryMode = "0750";
        RuntimeDirectoryPreserve = "yes";
        ExecStart = readEndpoints;
        ProtectSystem = "strict";
        SystemCallErrorNumber = "EPERM";
        TimeoutStartSec = "30s";
      };
  };

  systemd.services.${syncUnit} = {
    description = "Keep the home end of the edge tunnel in the CrowdSec allowlist";
    wants = [ "network-online.target" ];
    requires = [ "${readerUnit}.service" ];
    after = [
      "network-online.target"
      "crowdsec.service"
      "${readerUnit}.service"
    ];
    serviceConfig = mkHardened { umask = "0077"; } // {
      Type = "oneshot";
      User = "crowdsec";
      Group = "crowdsec";
      ExecStart = lib.escapeShellArgs [
        (lib.getExe syncHomeIp)
        endpointsFile
        topology.nodes.minz-home-nix-0.networks.edge.publicKey
        (lib.getExe' config.services.crowdsec.package "cscli")
      ];
      ProtectSystem = "strict";
      ReadOnlyPaths = [ endpointsDir ];
      ReadWritePaths = [ "/var/lib/crowdsec/data" ];
      SystemCallErrorNumber = "EPERM";
      TimeoutStartSec = "2min";
    };
  };

  systemd.timers.${syncUnit} = {
    description = "Check the home end of the edge tunnel for an address change";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "5min";
    };
  };
}
