{
  dummySecret,
  fixtures,
  identities,
  labTest,
  labTopology,
  labctl,
  lib,
  phase,
  pkgs,
  roles,
}:
let
  inherit (labTopology) addresses hosts;
  known = {
    inherit (addresses) desktop phone;
    inherit (hosts)
      broker
      obs
      pki
      unifi
      ;
    checks = lib.concatStringsSep " " (import ../../modules/lib/broker-required-checks.nix);
    audit = "${../../scripts/broker_audit.py}";
    fixtures = "${fixtures}";
    phase = toString phase;
    python = lib.getExe pkgs.python3;
    secret = dummySecret;
    sqlite = lib.getExe pkgs.sqlite;
  };
in
labTest {
  name = "4-obs" + lib.optionalString (phase != 4) "-phase${toString phase}";
  inherit phase;
  globalTimeout = 900;
  hosts = {
    minz-broker-0 = {
      virtualisation.memorySize = 768;
      environment.systemPackages = [ labctl ];
    };
    minz-obs-0 = {
      lab.persistInMemory = true;
      virtualisation.memorySize = 1536;
    };
    minz-pki-0.virtualisation.memorySize = 1024;
    minz-unifi-0 = {
      virtualisation.memorySize = 1024;
      system.nixos.label = lib.mkIf (phase >= 6) (lib.mkOverride 40 "26.05.20260101.abcdef0");
    };
  };
  others.stub.imports = [
    roles.everything
    roles.standIns
  ]
  ++ lib.optional (phase >= 6) (
    import ./git-server.nix {
      inherit
        fixtures
        identities
        labTopology
        lib
        pkgs
        ;
    }
  );
  testScript = lib.concatStringsSep "\n\n" [
    (builtins.readFile ./common.py)
    (builtins.readFile ./alerts.py)
    (builtins.readFile ./sshca.py)
    "LAB: dict[str, str] = json.loads(${builtins.toJSON (builtins.toJSON known)})"
    (builtins.readFile ./releases.py)
    (builtins.readFile ./4-obs.py)
  ];
}
