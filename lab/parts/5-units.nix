{
  fixtures,
  identities,
  labTest,
  labTopology,
  labctl,
  lib,
  pkgs,
  roles,
}:
let
  inherit (labTopology) addresses hosts;
  unitActions = import ../../modules/lib/broker-unit-actions.nix { inherit lib; };
  known = {
    inherit (addresses) phone;
    inherit (hosts) broker unifi;
    bash = lib.getExe pkgs.bash;
    fixtures = "${fixtures}";
    nft = lib.getExe pkgs.nftables;
    sleep = "${pkgs.coreutils}/bin/sleep";
    sqlite = lib.getExe pkgs.sqlite;
    units = builtins.toJSON (
      unitActions.onTargets [
        "minz-unifi-0"
        "minz-runner-0"
      ]
    );
  };
  agentUid = "1101";
  agentTable = 101;
in
labTest {
  name = "5-units";
  phase = 5;
  globalTimeout = 600;
  hosts = {
    minz-broker-0 = {
      virtualisation.memorySize = 768;
      environment.systemPackages = [ labctl ];
    };
    minz-pki-0 = {
      virtualisation.memorySize = 1024;
      environment.systemPackages = [ labctl ];
    };
    minz-unifi-0.virtualisation.memorySize = 1024;
  };
  others.stub = {
    imports = [
      roles.everything
      roles.standIns
      ../../modules/nixos/agent-host.nix
    ];
    homelab.agentHost = {
      enable = true;
      allowBrokerApi = true;
      package = pkgs.writeShellScriptBin "t3" "exec ${pkgs.coreutils}/bin/sleep infinity";
    };
    nixpkgs.overlays = [ (_: _: { inherit (pkgs) brokerctl; }) ];
    systemd.tmpfiles.rules = [
      "d /mnt 0755 root root -"
      "d /run/WSL 0755 root root -"
    ];
    environment.etc."ssl/internal-ca.crt".text = lib.mkForce identities.certificates.root.pem;
    environment.systemPackages = [
      (pkgs.writers.writePython3Bin "lab-mcp" { flakeIgnore = [ "E501" ]; } (builtins.readFile ./mcp.py))
    ];
    systemd.network.networks."10-incus_bridge" = {
      routingPolicyRules = [
        {
          User = agentUid;
          Table = agentTable;
          Priority = agentTable;
        }
      ];
      routes = [
        {
          Destination = "${hosts.broker}/32";
          PreferredSource = addresses.desktop;
          Scope = "link";
          Table = agentTable;
        }
      ];
    };
  };
  testScript = lib.concatStringsSep "\n\n" [
    (builtins.readFile ./common.py)
    (builtins.readFile ./sshca.py)
    "LAB: dict[str, str] = json.loads(${builtins.toJSON (builtins.toJSON known)})"
    (builtins.readFile ./5-units.py)
  ];
}
