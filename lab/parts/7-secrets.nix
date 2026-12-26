{
  ageKeys,
  dummySecret,
  fixtures,
  identities,
  labTest,
  labTopology,
  lib,
  pkgs,
  roles,
}:
let
  inherit (labTopology) addresses;
  inherit (identities) secret_recipients;
  file = "secrets/minz-unifi-0.yaml";
  deployed = "/var/lib/lab-secrets/minz-unifi-0.yaml";
  consumer = "lab-secret-consumer";
  recipients = [
    identities.age
    secret_recipients.desktop
    secret_recipients.rpc
  ];
  initial =
    pkgs.runCommand "lab-unifi-secrets.yaml"
      {
        nativeBuildInputs = [
          pkgs.jq
          pkgs.sops
        ];
      }
      ''
        jq -n '{ lab_rotated_token: "lab-initial-value", lab_untouched: "lab-untouched-value" }' \
          | sops --config /dev/null encrypt --age ${lib.concatStringsSep "," recipients} \
            --input-type json --output-type yaml --filename-override s.yaml > $out
      '';
  known = {
    inherit (addresses) desktop phone;
    inherit
      consumer
      deployed
      file
      recipients
      ;
    inherit (secret_recipients) rpc;
    fixtures = "${fixtures}";
    initial = "${initial}";
    keys = "${ageKeys}";
    secret = dummySecret;
    sqlite = lib.getExe pkgs.sqlite;
  };
in
labTest {
  name = "7-secrets";
  phase = 7;
  globalTimeout = 300;
  hosts = {
    minz-broker-0.virtualisation.memorySize = 768;
    minz-obs-0 = {
      lab.persistInMemory = true;
      virtualisation.memorySize = 1536;
    };
    minz-pki-0.virtualisation.memorySize = 1024;
    minz-unifi-0 = {
      virtualisation.memorySize = 1024;
      system.activationScripts.labSecretSeed = "[ -e ${deployed} ] || install -D -m 0600 ${initial} ${deployed}";
      system.activationScripts.setupSecrets.deps = [ "labSecretSeed" ];
      sops.secrets.lab_rotated_token = {
        sopsFile = lib.mkOverride 5 deployed;
        restartUnits = [ "${consumer}.service" ];
      };
      systemd.services.${consumer} = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          RuntimeDirectory = consumer;
          ExecStart = pkgs.writeShellScript consumer ''
            ${pkgs.coreutils}/bin/sha256sum < /run/secrets/lab_rotated_token > "$RUNTIME_DIRECTORY/sha256"
          '';
        };
      };
    };
  };
  standIns.minz-unifi-0 = [
    {
      path = [
        "systemd"
        "services"
        consumer
      ];
      reason = "stands in for the service that reads the rotated secret";
      side = "lab";
    }
  ];
  others.stub = {
    imports = [
      roles.everything
      roles.standIns
      (import ./git-server.nix {
        inherit
          fixtures
          identities
          labTopology
          lib
          pkgs
          ;
      })
    ];
    environment.systemPackages = [
      pkgs.age
      pkgs.sops
    ];
  };
  testScript = lib.concatStringsSep "\n\n" [
    (builtins.readFile ./common.py)
    (builtins.readFile ./sshca.py)
    (builtins.readFile ./alerts.py)
    "LAB: dict[str, Any] = json.loads(${builtins.toJSON (builtins.toJSON known)})"
    (builtins.readFile ./releases.py)
    (builtins.readFile ./7-secrets.py)
  ];
}
