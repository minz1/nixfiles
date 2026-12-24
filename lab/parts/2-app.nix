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
    inherit (addresses) phone;
    fixtures = "${fixtures}";
    openssl = lib.getExe pkgs.openssl;
    sqlite = lib.getExe pkgs.sqlite;
  };
in
labTest {
  name = "2-app";
  phase = 2;
  globalTimeout = 240;
  hosts.minz-broker-0.virtualisation.memorySize = 768;
  others = {
    stub.imports = [
      roles.stub
      roles.standIns
    ];
    clients = {
      imports = [ roles.direct ];
      virtualisation.memorySize = 2048;
      environment.systemPackages = [ pkgs.chromium ];
      systemd.services.lab-browser-trust = {
        wantedBy = [ "multi-user.target" ];
        path = [ pkgs.nssTools ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          mkdir -p /root/.pki/nssdb
          certutil -d sql:/root/.pki/nssdb -N --empty-password
          for ca in root ui-ca; do
            certutil -d sql:/root/.pki/nssdb -A -n "lab-$ca" -t C,, -i "${fixtures}/$ca.crt"
          done
        '';
      };
    };
  };
  testScript = lib.concatStringsSep "\n\n" [
    (builtins.readFile ./common.py)
    "LAB: dict[str, str] = json.loads(${builtins.toJSON (builtins.toJSON known)})"
    (builtins.readFile ./2-app.py)
  ];
}
