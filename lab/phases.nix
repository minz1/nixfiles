{
  fixtures,
  identities,
  lib,
  topology,
}:
let
  desktopIp = topology.nodes.minz-desktop.networks.mgmt.ip;
  switches = {
    "3" = {
      minz-broker-0 = {
        homelab.broker = {
          apiListener = true;
          api = {
            clientCaFile = "${fixtures}/agent-ca.crt";
            identities = [
              {
                uri = "spiffe://minz1.com/agent/minz-desktop";
                source = desktopIp;
              }
              {
                uri = "spiffe://minz1.com/publisher/minz-desktop";
                source = desktopIp;
              }
            ];
            publisherKeys = [
              {
                inherit (identities.publishers.manifest) id public_key;
              }
            ];
          };
        };
      };
      minz-obs-0 = {
        homelab.brokerAlerts.apiAuthFailed = true;
      };
    };
  };
in
phase: host: {
  imports = lib.concatLists (
    lib.mapAttrsToList (
      opened: hosts: lib.optional (lib.toInt opened <= phase && hosts ? ${host}) hosts.${host}
    ) switches
  );
}
