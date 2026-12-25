{
  fixtures,
  labTest,
  labTopology,
  lib,
  pkgs,
  roles,
}:
let
  inherit (labTopology) addresses hosts;
  known = {
    inherit (addresses)
      desktop
      edgeTunnel
      ;
    inherit (hosts)
      broker
      obs
      pki
      ;
    fixtures = "${fixtures}";
    nft = lib.getExe pkgs.nftables;
  };
in
labTest {
  name = "3-foreign";
  phase = 3;
  globalTimeout = 300;
  hosts = {
    minz-broker-0.virtualisation.memorySize = 768;
    minz-obs-0 = {
      lab.persistInMemory = true;
      virtualisation.memorySize = 1536;
    };
    minz-pki-0.virtualisation.memorySize = 1024;
  };
  others = {
    gw.imports = [ roles.gateway ];
    clients = {
      imports = [
        roles.clients
        ../../modules/nixos/agent-host.nix
        (roles.listening [ "127.0.0.1:3773" ])
      ];
      homelab.agentHost = {
        enable = true;
        allowBrokerApi = true;
        package = pkgs.hello;
      };
      systemd.services.agent-t3.enable = lib.mkForce false;
      nixpkgs.overlays = [ (_: _: { inherit (pkgs) brokerctl; }) ];
    };
  };
  testScript = lib.concatStringsSep "\n\n" [
    (builtins.readFile ./common.py)
    "LAB: dict[str, str] = json.loads(${builtins.toJSON (builtins.toJSON known)})"
    (builtins.readFile ./3-foreign.py)
  ];
}
