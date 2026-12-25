{
  config,
  lib,
  llm-agents,
  pkgs,
  topology,
  ...
}:
let
  cfg = config.homelab.agentHost;
  user = "agent";
  uid = 1101;
  home = "/var/lib/agent-workspace";
  nixbldGid = toString config.ids.gids.nixbld;
  ruleLines = lib.concatMapStringsSep "\n    ";

  serviceEndpoint =
    name:
    let
      service = topology.services.${name};
    in
    {
      address = topology.nodes.${service.host}.networks.incus_bridge.ip;
      inherit (service) port;
    };

  brokerHost = "minz-broker-0";
  brokerApiEndpoint = {
    address = topology.nodes.${brokerHost}.networks.incus_bridge.ip;
    port = 8443;
  };
  brokerDir = "broker";
  brokerEnvironment = {
    BROKER_URL = "https://${brokerHost}.internal:${toString brokerApiEndpoint.port}";
    BROKER_CA = "/etc/ssl/internal-ca.crt";
    BROKER_CERT = "${home}/${brokerDir}/client.crt";
    BROKER_KEY = "${home}/${brokerDir}/client.key";
  };
  brokerMcpServer = pkgs.writeText "agent-broker-mcp.json" (
    builtins.toJSON {
      command = lib.getExe pkgs.brokerctl;
      args = [ "mcp" ];
      env = brokerEnvironment;
    }
  );
  brokerMcpInstall = pkgs.writers.writePython3Bin "agent-broker-mcp" {
    libraries = [ pkgs.python3Packages.tomlkit ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ../../scripts/agent_broker_mcp.py);

  effectiveEndpoints = lib.unique (
    cfg.allowedEndpoints ++ lib.optional cfg.allowBrokerApi brokerApiEndpoint
  );

  egressRules = pkgs.writeText "agent-egress.nft" ''
    table inet agent-egress
    delete table inet agent-egress
    table inet agent-egress {
      chain output {
        type filter hook output priority filter; policy accept;
        meta skuid ${toString uid} jump restricted
        meta skgid ${nixbldGid} jump restricted
      }
      chain restricted {
        ${ruleLines (
          port: "oifname \"lo\" tcp dport ${toString port} counter reject with tcp reset"
        ) cfg.blockedLoopbackPorts}
        ${ruleLines (
          address: "ip daddr ${address} meta l4proto { tcp, udp } th dport 53 accept"
        ) cfg.dnsServers}
        ${ruleLines (e: "ip daddr ${e.address} tcp dport ${toString e.port} accept") effectiveEndpoints}
        ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 } counter reject with icmpx admin-prohibited
        ip6 daddr { fc00::/7, fe80::/10 } counter reject with icmpx admin-prohibited
      }
    }
  '';
in
{
  options.homelab.agentHost = {
    enable = lib.mkEnableOption "an isolated user and headless T3 Code server for AI agents";

    allowBrokerApi = lib.mkEnableOption "egress from the agent user to the escalation broker's API port";

    package = lib.mkOption {
      type = lib.types.package;
      default = llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.t3code;
      defaultText = lib.literalExpression "llm-agents.packages.\${system}.t3code";
      description = "T3 Code package that provides the t3 binary.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 3774;
      description = "Loopback port of the agent's T3 Code server.";
    };

    memoryMax = lib.mkOption {
      type = lib.types.str;
      default = "8G";
      example = "50%";
      description = "MemoryMax of agent-t3.service, which covers T3 Code and every agent it starts.";
    };

    blockedLoopbackPorts = lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [ 3773 ];
      description = "TCP ports of other users' loopback services that the agent and Nix build users may not reach. The default is the desktop T3 Code server.";
    };

    dnsServers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "10.255.255.254" ];
      description = "Private IPv4 resolvers the agent and Nix build users may query on port 53. The default is the WSL DNS tunnel; with dnsTunneling disabled WSL uses the NAT gateway instead.";
    };

    allowedEndpoints = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            address = lib.mkOption {
              type = lib.types.str;
              description = "Private IPv4 address to allow.";
            };
            port = lib.mkOption {
              type = lib.types.port;
              description = "TCP port to allow.";
            };
          };
        }
      );
      default =
        map serviceEndpoint [
          "attic"
          "git"
          "git-ssh"
        ]
        ++ lib.optional cfg.allowBrokerApi brokerApiEndpoint;
      defaultText = lib.literalExpression "the attic, git and git-ssh services in common/services.nix, plus the broker API when allowBrokerApi is enabled";
      description = "TCP endpoints exempt from the private network block.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion =
            config.users.users.${user}.extraGroups == [ ]
            && !lib.any (group: lib.elem user group.members) (
              lib.attrValues (lib.filterAttrs (name: _: name != user) config.users.groups)
            );
          message = "homelab.agentHost: ${user} must not be in any group but its own.";
        }
        {
          assertion =
            lib.intersectLists [
              "*"
              user
              "@${user}"
            ] config.nix.settings.trusted-users == [ ];
          message = "homelab.agentHost: ${user} must not be a trusted Nix user.";
        }
        {
          assertion = !(config.networking.nftables.enable && config.networking.nftables.flushRuleset);
          message = "homelab.agentHost: networking.nftables.flushRuleset would drop the agent egress rules.";
        }
      ];

      users.groups.${user}.gid = uid;
      users.users.${user} = {
        isNormalUser = true;
        inherit uid home;
        group = user;
        homeMode = "0700";
        packages = [ cfg.package ];
      };

      systemd.services.agent-egress = {
        description = "Block agent traffic to private networks";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-pre.target" ];
        before = [
          "network-pre.target"
          "shutdown.target"
        ];
        after = [ "nftables.service" ];
        reloadIfChanged = true;
        unitConfig.DefaultDependencies = false;
        conflicts = [ "shutdown.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${lib.getExe pkgs.nftables} -f ${egressRules}";
          ExecReload = "${lib.getExe pkgs.nftables} -f ${egressRules}";
          ExecStop = "${lib.getExe pkgs.nftables} destroy table inet agent-egress";
        };
      };

      systemd.services.agent-t3 = {
        description = "Headless T3 Code server for agents";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        bindsTo = [ "agent-egress.service" ];
        after = [
          "agent-egress.service"
          "network-online.target"
        ];
        path = [
          "/run/current-system/sw"
          pkgs.bash
          pkgs.bubblewrap
          pkgs.git
          pkgs.openssh
        ];
        environment.SHELL = lib.getExe pkgs.bash;
        serviceConfig = {
          User = user;
          Group = user;
          ExecStart = lib.escapeShellArgs [
            (lib.getExe cfg.package)
            "serve"
            "--host"
            "127.0.0.1"
            "--port"
            (toString cfg.port)
            "--base-dir"
            "${home}/t3"
          ];
          StandardOutput = "null";
          StandardError = "journal";
          Restart = "on-failure";
          RestartSec = 5;
          SuccessExitStatus = 130;
          MemoryMax = cfg.memoryMax;

          StateDirectory = [
            "agent-workspace"
            "agent-workspace/repos"
            "agent-workspace/t3"
          ];
          StateDirectoryMode = "0700";
          WorkingDirectory = "${home}/repos";
          UMask = "0077";

          ProtectHome = "tmpfs";
          ProtectSystem = "strict";
          InaccessiblePaths = [
            "-/mnt"
            "-/run/WSL"
          ];
          PrivateTmp = true;
          PrivateDevices = true;
          ProtectProc = "invisible";
          NoNewPrivileges = true;
          CapabilityBoundingSet = "";
          AmbientCapabilities = "";
          RestrictSUIDSGID = true;
          RestrictRealtime = true;
          LockPersonality = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_NETLINK"
            "AF_UNIX"
          ];
        };
      };
    })
    (lib.mkIf (cfg.enable && cfg.allowBrokerApi) {
      networking.hosts.${brokerApiEndpoint.address} = [ "${brokerHost}.internal" ];

      environment.etc."ssl/internal-ca.crt" = {
        text = lib.mkDefault (lib.concatMapStrings builtins.readFile (import ../../common/internal-ca.nix));
        mode = lib.mkDefault "0444";
      };

      users.users.${user}.packages = [ pkgs.brokerctl ];

      systemd.services.agent-t3 = {
        path = [ pkgs.brokerctl ];
        environment = brokerEnvironment;
        serviceConfig = {
          StateDirectory = [ "agent-workspace/${brokerDir}" ];
          ExecStartPre = [ "${lib.getExe brokerMcpInstall} ${brokerMcpServer} ${home}" ];
        };
      };
    })
    (lib.mkIf (cfg.enable && !cfg.allowBrokerApi) {
      systemd.services.agent-t3.serviceConfig.ExecStartPre = [
        "${lib.getExe brokerMcpInstall} --remove ${home}"
      ];
    })
  ];
}
