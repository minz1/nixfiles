{
  config,
  lib,
  pkgs,
  mkHardened,
  ...
}:

let
  cfg = config.homelab.health;
  textfileDir = "/run/prometheus-node-exporter-textfile";
  fleetHealth = pkgs.writeShellApplication {
    name = "fleet-health";
    runtimeInputs = [
      pkgs.bash
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      config.systemd.package
    ];
    runtimeEnv.HEALTH_PROBES = pkgs.writeText "health-probes.json" (builtins.toJSON cfg.probes);
    text = builtins.readFile ../../scripts/fleet-health.sh;
  };
in
{
  options.homelab.health.probes = lib.mkOption {
    default = { };
    description = "Local service probes run by fleet-health and exported as homelab_health_probe_ok.";
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          url = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "URL to request; exclusive with tcpPort.";
          };
          tcpPort = lib.mkOption {
            type = lib.types.nullOr lib.types.port;
            default = null;
            description = "Port on 127.0.0.1 that must accept a connection; exclusive with url.";
          };
          expectStatus = lib.mkOption {
            type = lib.types.nonEmptyListOf lib.types.int;
            default = [ 200 ];
            description = "HTTP status codes that count as healthy.";
          };
          caFile = lib.mkOption {
            type = lib.types.nullOr lib.types.path;
            default = null;
            description = "CA bundle for an https url; null uses the system trust store.";
          };
          timeoutSec = lib.mkOption {
            type = lib.types.ints.positive;
            default = 5;
            description = "Seconds before the probe counts as failed.";
          };
        };
      }
    );
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.probes == { } || !config.homelab.agentHeartbeat.enable;
          message = "homelab.health.probes needs the default textfile directory, which homelab.agentHeartbeat replaces";
        }
      ]
      ++ lib.mapAttrsToList (name: p: {
        assertion =
          (p.url == null) != (p.tcpPort == null) && builtins.match "[a-z0-9][a-z0-9-]*" name != null;
        message = "homelab.health.probes.${name}: set exactly one of url and tcpPort, and use only a-z, 0-9 and - in the name";
      }) cfg.probes;

      environment.systemPackages = [ fleetHealth ];
    }
    (lib.mkIf (cfg.probes != { }) {
      systemd.services.fleet-health = {
        description = "Export local service health to the node exporter textfile collector";
        serviceConfig = mkHardened { } // {
          Type = "oneshot";
          ExecStart = "${lib.getExe fleetHealth} --textfile ${textfileDir}/fleet-health.prom";
          ProtectSystem = "strict";
          ReadWritePaths = [ textfileDir ];
          TimeoutStartSec = "1min";
        };
      };
      systemd.timers.fleet-health = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitActiveSec = "2min";
          AccuracySec = "10s";
        };
      };
    })
  ];
}
