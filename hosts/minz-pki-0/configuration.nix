{
  config,
  lib,
  node,
  topology,
  ...
}:

let
  stepCaPort = topology.services.step-ca.port;
  caSettings = builtins.fromJSON (builtins.readFile ./ca.json);
  certLifetime = "${toString topology.contracts.pki.certLifetimeHours}h";
  brokerCa = config.homelab.brokerCa;
  brokerSsh = (import ./broker-ssh.nix { inherit lib topology; }).provisioner brokerCa.jwk;
in
{
  imports = [
    ./broker-ca.nix
    ./broker-evidence.nix
  ];

  system.stateVersion = "25.11";

  homelab.opkssh.enable = false;

  nix.gc = {
    dates = lib.mkForce "daily";
    options = lib.mkForce "--delete-older-than 3d";
  };

  environment.etc."step-ca/certs/root_ca.crt".source = ./root_ca_2026_12.crt;
  environment.etc."step-ca/certs/intermediate_ca.crt".source = ./intermediate_ca_2026_12.crt;

  sops.secrets.step_ca_password = {
    restartUnits = [
      "step-ca.service"
    ];
    owner = "step-ca";
  };

  sops.secrets.step_ca_intermediate_key = {
    owner = "step-ca";
    restartUnits = [ "step-ca.service" ];
  };

  services.step-ca = {
    enable = true;
    address = "0.0.0.0";
    port = stepCaPort;
    settings =
      caSettings
      // {
        root = "/etc/step-ca/certs/root_ca.crt";
        crt = "/etc/step-ca/certs/intermediate_ca.crt";
        key = config.sops.secrets.step_ca_intermediate_key.path;
        db = {
          type = "badgerv2";
          dataSource = "/var/lib/step-ca/db";
          badgerFileLoadingMode = "";
        };
        authority = caSettings.authority // {
          provisioners =
            map (
              p:
              if p.type == "ACME" then
                p
                // {
                  claims = {
                    defaultTLSCertDuration = certLifetime;
                    maxTLSCertDuration = certLifetime;
                  };
                }
              else
                p
            ) caSettings.authority.provisioners
            ++ lib.optional brokerCa.enable brokerSsh;
        };
      }
      // lib.optionalAttrs brokerCa.enable {
        logger.format = "json";
        ssh.userKey = "/run/credentials/step-ca.service/ssh_user_ca";
      };
    intermediatePasswordFile = config.sops.secrets.step_ca_password.path;
  };

  networking.firewall.allowedTCPPorts = [ stepCaPort ];

  homelab.health.probes.step-ca = {
    url = "https://${node.networks.incus_bridge.ip}:${toString stepCaPort}/health";
    caFile = "/etc/ssl/internal-ca.crt";
  };

  homelab.backups.targets.step-ca-db = {
    paths = [ "/var/lib/private/step-ca" ];
    prepareCommand = "systemctl stop step-ca.service";
    cleanupCommand = "systemctl start step-ca.service";
    timerConfig = {
      OnCalendar = "*-*-* 03:00:00";
      RandomizedDelaySec = "30m";
      Persistent = true;
    };
  };

  systemd.services."acme-minz-pki-0.internal" = {
    after = [ "step-ca.service" ];
    wants = [ "step-ca.service" ];
  };
  systemd.services."acme-order-renew-minz-pki-0.internal" = {
    after = [ "step-ca.service" ];
    wants = [ "step-ca.service" ];
  };

  environment.persistence."/persist".directories = [
    {
      directory = "/var/lib/private/step-ca";
      mode = "0700";
    }
  ];
}
