{
  config,
  lib,
  ...
}:

let
  cfg = config.homelab.agentHeartbeat;
  dir = "/var/lib/agent-heartbeat";
in
{
  options.homelab.agentHeartbeat = {
    enable = lib.mkEnableOption "agent loop heartbeats exported through the node exporter textfile collector";
    users = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Users whose agent loops and Claude Code hooks write heartbeats.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.agent-heartbeat.members = cfg.users;

    systemd.tmpfiles.rules = [ "d ${dir} 2775 root agent-heartbeat - -" ];

    environment.persistence."/persist".directories = lib.mkIf (config.fileSystems ? "/persist") [
      {
        directory = dir;
        user = "root";
        group = "agent-heartbeat";
        mode = "2775";
      }
    ];

    services.prometheus.exporters.node.extraFlags = [
      "--collector.textfile.directory=${dir}"
    ];
  };
}
