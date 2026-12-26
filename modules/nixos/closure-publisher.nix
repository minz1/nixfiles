{
  config,
  lib,
  pkgs,
  topology,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.homelab.closurePublisher;
  name = "closure-publisher";
  uid = 904;
  stateDir = "/var/lib/${name}";
  gitHost = "git.minz1.com";
  gitNode = topology.services.git-ssh.host;
  atticHost = topology.services.attic.host;
  brokerHost = "minz-broker-0";
  addressOf = host: topology.nodes.${host}.networks.incus_bridge.ip;
  inherit (import ../lib/release-signers.nix { inherit lib; }) usable;

  ssh = import ../lib/git-ssh.nix { inherit lib pkgs; } {
    host = gitHost;
    hostKey = cfg.gitHostKey;
    keyFile = "${stateDir}/git-key";
  };
  programs = pkgs.buildEnv {
    name = "${name}-programs";
    paths = [
      ssh
      pkgs.attic-client
      pkgs.gitMinimal
      config.nix.package
    ];
    pathsToLink = [ "/bin" ];
  };

  configuration =
    pkgs.runCommand "${name}.json"
      {
        nativeBuildInputs = [ pkgs.closure-publisher ];
        value = builtins.toJSON {
          state_dir = stateDir;
          store_root = "${stateDir}/nix";
          inherit (pkgs.stdenv.hostPlatform) system;
          upstream_cache_url = cfg.upstreamCacheUrl;
          upstream_public_key = cfg.upstreamPublicKey;
          roots_file = "/etc/ssl/certs/ca-bundle.crt";
          required_checks = import ../lib/broker-required-checks.nix;
          git = {
            repo_url = "ssh://git@${gitHost}/minz1/nixfiles.git";
            clone_dir = "${stateDir}/nixfiles.git";
            signers_file = "${cfg.signersFile}";
          };
          attic = {
            url = "https://${atticHost}.internal";
            token_file = "${stateDir}/attic-token";
          };
          broker = {
            url = "https://${brokerHost}.internal:8443";
            ca_file = "/etc/ssl/internal-ca.crt";
            cert_file = "${stateDir}/client.crt";
            key_file = "${stateDir}/client.key";
          };
          signing = {
            key_id = cfg.signingKeyId;
            key_file = "${stateDir}/manifest.key";
          };
          programs = lib.genAttrs [
            "attic"
            "git"
            "nix"
            "ssh"
          ] (program: "${programs}/bin/${program}");
        };
        passAsFile = [ "value" ];
      }
      ''
        cp "$valuePath" $out
        closure-publisher --config $out --check-config
      '';
in
{
  imports = [ ./internal-ca-file.nix ];

  options.homelab.closurePublisher = {
    enable = lib.mkEnableOption "the timer that builds signed releases and publishes their closures for brokered deployments";

    upstreamCacheUrl = mkOption {
      type = types.str;
      default = "https://cache.nixos.org";
      description = "The one binary cache that the private store may take paths from.";
    };

    upstreamPublicKey = mkOption {
      type = types.str;
      default = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=";
      description = "Key that has to sign every path of the upstream cache.";
    };

    signersFile = mkOption {
      type = types.path;
      default = ../../common/release-signers;
      description = "SSH public keys that may sign a release tag, in the format of ssh-keygen's allowed signers.";
    };

    gitHostKey = mkOption {
      type = types.str;
      default = (import ../../common/ssh-host-keys.nix).${gitNode} or "";
      defaultText = lib.literalExpression "the key of the Git server in common/ssh-host-keys.nix";
      description = "Pinned SSH host public key of ${gitHost}.";
    };

    signingKeyId = mkOption {
      type = types.str;
      default = "minz-desktop-1";
      description = "Name of the manifest signing key, as the broker and the targets pin it.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = usable (builtins.readFile cfg.signersFile);
        message = "homelab.closurePublisher: ${toString cfg.signersFile} needs release keys, one `<name> namespaces=\"git\" ssh-ed25519 <key>` per line.";
      }
      {
        assertion = cfg.gitHostKey != "";
        message = "homelab.closurePublisher: common/ssh-host-keys.nix has no host key for ${gitNode}.";
      }
      {
        assertion =
          lib.intersectLists [
            "*"
            name
            "@${name}"
          ] config.nix.settings.trusted-users == [ ];
        message = "homelab.closurePublisher: ${name} must not be a trusted Nix user.";
      }
    ];

    networking.hosts = {
      ${addressOf atticHost} = [ "${atticHost}.internal" ];
      ${addressOf brokerHost} = [ "${brokerHost}.internal" ];
    };

    users.groups.${name}.gid = uid;
    users.users.${name} = {
      isSystemUser = true;
      inherit uid;
      group = name;
      home = stateDir;
    };

    systemd.tmpfiles.settings.${name}.${stateDir}.d = {
      user = name;
      group = name;
      mode = "0700";
    };

    systemd.services.${name} = {
      description = "Build signed releases and publish their closures";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        User = name;
        Group = name;
        ExecStart = "${lib.getExe pkgs.closure-publisher} --config ${configuration}";
        TimeoutStartSec = "12h";
        StateDirectory = name;
        StateDirectoryMode = "0700";
        WorkingDirectory = stateDir;
        UMask = "0077";

        Nice = 10;
        CPUWeight = "idle";
        IOSchedulingClass = "idle";
        MemoryHigh = "10G";
        MemoryMax = "12G";

        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        InaccessiblePaths = [
          "-/mnt"
          "-/run/WSL"
        ];
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectControlGroups = true;
        RestrictRealtime = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_NETLINK"
          "AF_UNIX"
        ];
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "~@clock"
          "~@cpu-emulation"
          "~@module"
          "~@raw-io"
          "~@reboot"
          "~@swap"
        ];
        SystemCallErrorNumber = "EPERM";
      };
    };

    systemd.timers.${name} = {
      description = "Look for new signed releases";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitInactiveSec = "10min";
      };
    };
  };
}
