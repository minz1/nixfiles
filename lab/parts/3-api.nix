{
  fixtures,
  labTest,
  labTopology,
  lib,
  pkgs,
  roles,
}:
let
  inherit (labTopology) addresses;
  known = {
    inherit (addresses)
      desktop
      phone
      ;
    fixtures = "${fixtures}";
    openssl = lib.getExe pkgs.openssl;
    sqlite = lib.getExe pkgs.sqlite;
  };
in
labTest {
  name = "3-api";
  phase = 3;
  globalTimeout = 240;
  hosts.minz-broker-0 = {
    virtualisation.memorySize = 768;
    systemd.services."acme-minz-broker-0.internal".script = lib.mkForce ''
      [ ! -e out/fullchain.pem ] || exit 0
      install -m 0640 ${fixtures}/broker-api.key out/key.pem
      install -m 0640 ${fixtures}/intermediate.crt out/chain.pem
      install -m 0640 ${fixtures}/broker-api.crt out/cert.pem
      install -m 0640 ${fixtures}/broker-api.crt out/fullchain.pem
      cat out/key.pem out/fullchain.pem > out/full.pem
    '';
    systemd.services."acme-order-renew-minz-broker-0.internal".script = lib.mkForce "exit 0";
  };
  others = {
    stub.imports = [
      roles.stub
      roles.standIns
    ];
    clients.imports = [ roles.direct ];
  };
  testScript = lib.concatStringsSep "\n\n" [
    (builtins.readFile ./common.py)
    "LAB: dict[str, str] = json.loads(${builtins.toJSON (builtins.toJSON known)})"
    (builtins.readFile ./3-api.py)
  ];
}
