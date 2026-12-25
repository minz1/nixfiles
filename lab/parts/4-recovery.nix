{
  bareTarget,
  dummySecret,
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
  known = {
    inherit (addresses) phone;
    inherit (hosts) broker pki;
    inherit (identities) seed;
    fixtures = "${fixtures}";
    openssl = lib.getExe pkgs.openssl;
    secret = dummySecret;
    sqlite = lib.getExe pkgs.sqlite;
  };
in
labTest {
  name = "4-recovery";
  phase = 4;
  globalTimeout = 900;
  hosts = {
    minz-broker-0.virtualisation.memorySize = 768;
    minz-pki-0 = {
      virtualisation.memorySize = 1024;
      environment.systemPackages = [ labctl ];
    };
    minz-unifi-0.virtualisation.memorySize = 1024;
  };
  partly = [ "minz-runner-0" ];
  others = {
    minz-runner-0 = bareTarget 4 "minz-runner-0";
    stub.imports = [
      roles.everything
      roles.standIns
    ];
  };
  testScript = lib.concatStringsSep "\n\n" [
    (builtins.readFile ./common.py)
    (builtins.readFile ./sshca.py)
    "LAB: dict[str, str] = json.loads(${builtins.toJSON (builtins.toJSON known)})"
    (builtins.readFile ./4-recovery.py)
  ];
}
