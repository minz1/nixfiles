{
  dummySecret,
  fixtures,
  labTest,
  labTopology,
  lib,
  phase,
  pkgs,
  roles,
}:
let
  inherit (labTopology) addresses hosts;
  known = {
    inherit (addresses)
      desktop
      edgeMgmt
      edgePublic
      edgeTunnel
      gateway
      hub
      identity
      laptop
      phone
      services
      ;
    inherit (hosts)
      attic
      broker
      obs
      pki
      ;
    dig = lib.getExe' pkgs.dnsutils "dig";
    fixtures = "${fixtures}";
    phase = toString phase;
    secret = dummySecret;
  };
  counted.imports = [ ../tap.nix ];
in
labTest {
  name = if phase == 2 then "2-net" else "2-net-phase${toString phase}";
  inherit phase;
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
    stub = {
      imports = [
        counted
        roles.stub
        roles.standIns
        (roles.listening [
          "${addresses.identity}:9443"
          "${hosts.attic}:22"
        ])
      ];
      systemd.network.networks."10-incus_bridge".address = [ "${hosts.attic}/24" ];
    };
    gw = {
      imports = [
        counted
        roles.gateway
        (roles.listening [ "${addresses.gateway}:22" ])
      ];
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          address = [ "/lab.example/192.0.2.7" ];
          bind-dynamic = true;
          listen-address = [ addresses.gateway ];
          no-hosts = true;
          no-resolv = true;
        };
      };
    };
    clients.imports = [
      counted
      roles.clients
      (roles.listening [
        "${addresses.desktop}:443"
        "${addresses.edgePublic}:443"
      ])
    ];
  };
  testScript = lib.concatStringsSep "\n\n" [
    (builtins.readFile ./common.py)
    (builtins.readFile ./network.py)
    (builtins.readFile ./alerts.py)
    "LAB: dict[str, str] = json.loads(${builtins.toJSON (builtins.toJSON known)})"
    (builtins.readFile ./2-net.py)
  ];
}
