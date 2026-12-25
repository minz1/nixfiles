{
  fixtures,
  labTest,
  labTopology,
  labctl,
  lib,
  pkgs,
  roles,
}:
let
  inherit (labTopology) addresses hosts;
  known = {
    inherit (addresses) desktop;
    inherit (hosts)
      broker
      runner
      unifi
      ;
    fixtures = "${fixtures}";
    sqlite = lib.getExe pkgs.sqlite;
  };
in
labTest {
  name = "4-ca";
  phase = 4;
  globalTimeout = 420;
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
  others.clients.imports = [
    roles.everything
    roles.standIns
  ];
  testScript = lib.concatStringsSep "\n\n" [
    (builtins.readFile ./common.py)
    (builtins.readFile ./sshca.py)
    "LAB: dict[str, str] = json.loads(${builtins.toJSON (builtins.toJSON known)})"
    (builtins.readFile ./4-ca.py)
  ];
}
