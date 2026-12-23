{
  lib,
  config,
  pkgs,
  hostName,
  endpoints,
  mkHardened,
  ...
}:

let
  cfg = config.homelab.backups;

  # shared restic repository host for the fleet; rclone mirrors it to B2 separately
  rustfsAddr = endpoints.rustfs.ip;
  rustfsPort = endpoints.rustfs.port;
in
{
  options.homelab.backups.targets = lib.mkOption {
    default = { };
    description = "restic backup targets for this host, pushed to RustFS over WireGuard.";
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          paths = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            description = "Paths to back up for this target; /var/lib/nixos (the uid and gid maps) is always added.";
          };
          prepareCommand = lib.mkOption {
            type = lib.types.nullOr lib.types.lines;
            default = null;
            description = "Shell run before the backup.";
          };
          wants = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Units the backup starts and waits for first, e.g. the database prepareCommand dumps.";
          };
          cleanupCommand = lib.mkOption {
            type = lib.types.nullOr lib.types.lines;
            default = null;
            description = "Shell run after the backup.";
          };
          exclude = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
          };
          extraBackupArgs = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Extra arguments passed to restic backup.";
          };
          timerConfig = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = {
              OnCalendar = "daily";
              RandomizedDelaySec = "1h";
              Persistent = true;
            };
          };
          extraCapabilities = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Extra capabilities for this target's restic unit.";
          };
          extraSystemCallFilter = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Extra syscalls for this target's restic unit.";
          };
        };
      }
    );
  };

  config = lib.mkIf (cfg.targets != { }) {
    sops.secrets."restic-password" = { };
    sops.secrets."restic-s3-access-key".sopsFile = ../../secrets/shared/restic.yaml;
    sops.secrets."restic-s3-secret-key".sopsFile = ../../secrets/shared/restic.yaml;

    sops.templates."restic-s3-env" = {
      content = ''
        AWS_ACCESS_KEY_ID=${config.sops.placeholder."restic-s3-access-key"}
        AWS_SECRET_ACCESS_KEY=${config.sops.placeholder."restic-s3-secret-key"}
      '';
    };

    services.restic.backups = lib.mapAttrs (name: target: {
      repository = "s3:http://${rustfsAddr}:${toString rustfsPort}/backups/${hostName}/${name}";
      passwordFile = config.sops.secrets."restic-password".path;
      environmentFile = config.sops.templates."restic-s3-env".path;
      inherit (target) exclude timerConfig;
      paths = lib.unique (target.paths ++ [ "/var/lib/nixos" ]);
      backupPrepareCommand = target.prepareCommand;
      backupCleanupCommand =
        if target.cleanupCommand == null then
          null
        else
          ''
            if [ ! -f /run/restic-backups-${name}/cleaned ]; then
              ${target.cleanupCommand}
            fi
          '';
      initialize = true;
      extraBackupArgs = [ "--limit-upload=4096" ] ++ target.extraBackupArgs;
      runCheck = false;
      pruneOpts = [ ];
    }) cfg.targets;

    systemd.services = lib.mapAttrs' (
      name: target:
      let
        restic = lib.getExe config.services.restic.backups.${name}.package;
        earlyCleanup = pkgs.writeShellScript "restic-backups-${name}-cleanup-early" ''
          set -e
          ${target.cleanupCommand}
          touch /run/restic-backups-${name}/cleaned
        '';
      in
      lib.nameValuePair "restic-backups-${name}" {
        inherit (target) wants;
        after = target.wants;
        restartTriggers = [ config.sops.templates."restic-s3-env".content ];
        startLimitIntervalSec = 7200;
        startLimitBurst = 3;
        serviceConfig =
          mkHardened (
            let
              capabilities = [
                "CAP_DAC_OVERRIDE"
                "CAP_DAC_READ_SEARCH"
              ]
              ++ target.extraCapabilities;
            in
            {
              privateUsers = false;
              capabilityBoundingSet = capabilities;
              ambientCapabilities = capabilities;
              extraSystemCallFilter = target.extraSystemCallFilter;
            }
          )
          // {
            ExecStart = lib.mkAfter (
              lib.optional (target.cleanupCommand != null) earlyCleanup
              ++ [
                "${restic} unlock"
                "${restic} forget --prune --group-by host --keep-daily 3 --keep-weekly 2 --keep-monthly 3 --keep-yearly 100"
                "${restic} check --read-data-subset=5%"
              ]
            );
            Restart = "on-failure";
            RestartSec = "10min";
          };
      }
    ) cfg.targets;
  };
}
