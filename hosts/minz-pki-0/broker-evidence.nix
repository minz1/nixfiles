{
  config,
  lib,
  mkHardened,
  pkgs,
  topology,
  ...
}:

let
  brokerHost = "minz-broker-0";
  brokerIp = topology.nodes.${brokerHost}.networks.incus_bridge.ip;
  port = 9444;
  user = "broker-evidence";
in
{
  options.homelab.brokerEvidence.enable = lib.mkEnableOption "the record of the broker's SSH certificates, served to ${brokerHost}";

  config = lib.mkIf config.homelab.brokerEvidence.enable {
    assertions = [
      {
        assertion = config.homelab.brokerCa.enable;
        message = "homelab.brokerEvidence needs homelab.brokerCa.enable, which makes step-ca log JSON.";
      }
      {
        assertion = config.networking.firewall.backend == "iptables";
        message = "homelab.brokerEvidence opens its port with iptables rules, so it needs that firewall backend.";
      }
      {
        assertion = !lib.elem port config.networking.firewall.allowedTCPPorts;
        message = "homelab.brokerEvidence: TCP ${toString port} is open to every source.";
      }
    ];

    users.groups.${user} = { };
    users.users.${user} = {
      isSystemUser = true;
      group = user;
      extraGroups = [ "systemd-journal" ];
    };

    systemd.services.broker-evidence = {
      description = "Record of the SSH certificates step-ca signed for the broker";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-journald.service" ];
      unitConfig = {
        RequiresMountsFor = [ "/var/lib/${user}" ];
        StartLimitIntervalSec = 0;
      };
      serviceConfig =
        mkHardened {
          umask = "0022";
          privateUsers = false;
          addressFamilies = [ "AF_UNIX" ];
        }
        // {
          Type = "notify";
          ExecStart = "${lib.getExe pkgs.broker-evidence} --journalctl ${config.systemd.package}/bin/journalctl";
          User = user;
          Group = user;
          StateDirectory = user;
          StateDirectoryMode = "0700";
          RuntimeDirectory = user;
          RuntimeDirectoryMode = "0755";
          RuntimeDirectoryPreserve = "restart";
          ProtectSystem = "strict";
          PrivateNetwork = true;
          MemoryMax = "256M";
          TasksMax = 64;
          Restart = "always";
          RestartSec = 5;
        };
    };

    environment.persistence."/persist".directories = [
      {
        directory = "/var/lib/${user}";
        inherit user;
        group = user;
        mode = "0700";
      }
    ];

    homelab.internalProxy.servers.broker-evidence = {
      inherit port;
      clientAuth = "require";
      allowedClientNodes = [ brokerHost ];
      handshakeSources = [ "${brokerIp}/32" ];
      routes = [
        {
          match = [
            {
              method = [ "GET" ];
              path = [ "/head.json" ];
            }
          ];
          handle = [
            {
              handler = "file_server";
              root = "/run/${user}";
            }
          ];
        }
        {
          handle = [
            {
              handler = "static_response";
              status_code = 404;
            }
          ];
        }
      ];
    };

    homelab.drift.expectedListeners = [
      {
        inherit port;
        uid = toString config.users.users.caddy.uid;
      }
    ];

    networking.firewall.extraCommands = ''
      iptables -A nixos-fw -s ${brokerIp} -p tcp --dport ${toString port} -j nixos-fw-accept
    '';
  };
}
