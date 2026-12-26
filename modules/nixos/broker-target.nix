{
  config,
  hostName,
  lib,
  node,
  pkgs,
  topology,
  ...
}:

let
  inherit (lib) mkOption types;
  cfg = config.homelab.brokerTarget;
  tools = "${pkgs.broker-target-tools}/bin";
  accounts = {
    broker-deploy = {
      id = 1102;
      wrapper = "${tools}/broker-activate";
    };
    broker-ops = {
      id = 1103;
      wrapper = "${tools}/broker-unit";
    };
  };
  names = lib.attrNames accounts;

  persisted = config.fileSystems ? "/persist";
  stateDir = "/var/lib/deploy-txn";
  storedState = lib.optionalString persisted "/persist" + stateDir;

  transactions = cfg.publisherKeys != [ ];
  engine = "${pkgs.deploy-txn}/bin/deploy-txn";
  recovered = "/run/deploy-txn-recovered";
  engineConfig = {
    schema = 1;
    target_protocol = 1;
    host = hostName;
    inherit (pkgs.stdenv.hostPlatform) system;
    publisher_keys = map (k: { inherit (k) id public_key; }) cfg.publisherKeys;
    required_checks = import ../lib/broker-required-checks.nix;
    cache_url = "https://${topology.services.attic.host}.internal/broker-deploy";
    confirm_deadline_seconds = cfg.confirmDeadline;
    programs = {
      nix = "${config.nix.package}/bin/nix";
      nix_env = "${config.nix.package}/bin/nix-env";
      nix_store = "${config.nix.package}/bin/nix-store";
      systemctl = "${config.systemd.package}/bin/systemctl";
    };
  };
  untouched = {
    restartIfChanged = false;
    stopIfChanged = false;
  };

  units = map (a: a.unit) cfg.unitActions;
  inherit (import ../lib/broker-unit-actions.nix { inherit lib; }) guardsHost;
  declared =
    unit:
    let
      name = lib.removeSuffix ".service" unit;
    in
    config.systemd.services ? ${name} && config.systemd.services.${name}.enable;

  authorities = import ../lib/ssh-authorities.nix { inherit lib; };
  inherit (config.services.openssh) extraConfig settings;
  block = authorities.splitBlock extraConfig;
  sudo = config.security.sudo;
  rulesNaming =
    name:
    let
      inherit (accounts.${name}) id;
      users = [
        "ALL"
        name
        "%${name}"
        id
        "#${toString id}"
        "%#${toString id}"
      ];
      groups = [
        "ALL"
        name
        id
      ];
    in
    lib.concatMap (
      rule:
      lib.optionals (
        lib.intersectLists users rule.users != [ ] || lib.intersectLists groups rule.groups != [ ]
      ) rule.commands
    ) sudo.extraRules;
  commandOf = c: if lib.isString c then c else c.command;
  grantsEveryone = line: builtins.match "[[:space:]]*ALL[[:space:],].*" line != null;
  locked =
    name:
    let
      user = config.users.users.${name};
    in
    user.extraGroups == [ ]
    && user.openssh.authorizedKeys.keys == [ ]
    && user.openssh.authorizedKeys.keyFiles == [ ]
    && user.password == null
    && user.initialPassword == null
    && user.initialHashedPassword == null
    && user.hashedPasswordFile == null
    && lib.elem user.hashedPassword [
      null
      "!"
    ]
    && !lib.any (group: lib.elem name group.members) (
      lib.attrValues (lib.filterAttrs (group: _: group != name) config.users.groups)
    )
    &&
      lib.intersectLists [
        "*"
        name
        "@${name}"
      ] (config.nix.settings.trusted-users or [ ]) == [ ];
in
{
  options.homelab.brokerTarget = {
    enable = lib.mkEnableOption "logins with the escalation broker's SSH certificates";
    caPublicKey = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "Public half of the SSH user CA that signs the broker's certificates.";
    };
    unitActions = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            verb = mkOption {
              type = types.enum [
                "unit-start"
                "unit-restart"
              ];
            };
            unit = mkOption { type = types.strMatching "[a-z0-9][a-z0-9@.-]*\\.service"; };
          };
        }
      );
      default = [ ];
      description = "Every pair of verb and unit broker-unit may run on this host.";
    };
    publisherKeys = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            id = mkOption {
              type = types.strMatching "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?";
              description = "Name of the key in a signed manifest.";
            };
            public_key = mkOption {
              type = types.strMatching "[A-Za-z0-9_-]{43}";
              description = "Ed25519 public key in unpadded base64url.";
            };
          };
        }
      );
      default = [ ];
      description = "Keys that may sign the manifest of a deployment; any entry turns on deploy-txn, its units and the deploy lock.";
    };
    releaseSigners = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "SSH public keys that may sign a release; deploy-txn doesn't read them and trusts only publisherKeys.";
    };
    confirmDeadline = mkOption {
      type = types.ints.between 1 86400;
      default = 300;
      description = "Seconds the broker has to confirm a switched system before the host returns to the previous one.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.caPublicKey != null;
        message = "homelab.brokerTarget.enable needs homelab.brokerTarget.caPublicKey.";
      }
      {
        assertion = !lib.elem "control-plane" (node.roles or [ ]) && node.kind != "device";
        message = "homelab.brokerTarget: ${hostName} is a control-plane host or a device, so the broker may never reach it.";
      }
      {
        assertion =
          authorities.inSettings settings == [ ]
          && block.once
          && authorities.named block.others == [ ]
          && !authorities.hasMatch block.others;
        message = "homelab.brokerTarget: TrustedUserCAKeys, AuthorizedPrincipalsFile, AuthorizedPrincipalsCommand, or Match is set outside the broker's Match block.";
      }
      {
        assertion = lib.all locked names;
        message = "homelab.brokerTarget: the broker's users may have no other group, key, password or trust in Nix.";
      }
      {
        assertion = lib.all (name: map commandOf (rulesNaming name) == [ accounts.${name}.wrapper ]) names;
        message = "homelab.brokerTarget: each of the broker's users may run exactly one program with sudo.";
      }
      {
        assertion =
          sudo.enable
          && !lib.hasInfix "broker-" sudo.extraConfig
          && !lib.any grantsEveryone (lib.splitString "\n" sudo.configFile);
        message = "homelab.brokerTarget: security.sudo may not name the broker's users in extraConfig or grant ALL users anything.";
      }
      {
        assertion = lib.allUnique (map (a: "${a.verb} ${a.unit}") cfg.unitActions);
        message = "homelab.brokerTarget.unitActions lists an action twice.";
      }
      {
        assertion = !lib.any guardsHost units;
        message = "homelab.brokerTarget.unitActions names a unit that guards this host or belongs to the broker.";
      }
      {
        assertion = lib.all declared units;
        message = "homelab.brokerTarget.unitActions names a unit that ${hostName} doesn't have.";
      }
      {
        assertion = lib.allUnique (map (k: k.id) cfg.publisherKeys);
        message = "homelab.brokerTarget.publisherKeys lists a key ID twice.";
      }
    ];

    users.groups = lib.mapAttrs (_: a: { gid = a.id; }) accounts;
    users.users = lib.mapAttrs (name: a: {
      isNormalUser = true;
      uid = a.id;
      group = name;
      home = "/var/empty";
      createHome = false;
      shell = "${tools}/broker-gate";
    }) accounts;

    security.sudo.extraRules = lib.mapAttrsToList (name: a: {
      users = [ name ];
      runAs = "root";
      commands = [
        {
          command = a.wrapper;
          options = [ "NOPASSWD" ];
        }
      ];
    }) accounts;

    environment.etc = {
      "broker/actions.json".text = builtins.toJSON {
        actions = map (a: { inherit (a) unit verb; }) cfg.unitActions;
      };
      "ssh/broker_ca/user_ca.pub" = lib.mkIf (cfg.caPublicKey != null) {
        mode = "0444";
        source = cfg.caPublicKey;
      };
      "deploy-txn/config.json" = lib.mkIf transactions {
        mode = "0444";
        text = builtins.toJSON engineConfig;
      };
    }
    // lib.mapAttrs' (
      name: _:
      lib.nameValuePair "ssh/broker_principals/${name}" {
        mode = "0444";
        text = "${name}-${hostName}\n";
      }
    ) accounts;

    services.openssh.extraConfig = lib.mkAfter authorities.matchBlock;
    security.pam.services = authorities.pamServices;

    networking.firewall.extraInputRules = lib.mkIf (node.networks ? mgmt) ''
      iifname "${topology.networks.mgmt.interface}" ip saddr ${topology.nodes.minz-home-nix-0.networks.mgmt.ip} tcp dport 22 accept
    '';

    environment.systemPackages = lib.mkIf transactions [ pkgs.deploy-txn ];
    nix.settings.fsync-store-paths = lib.mkIf transactions true;

    systemd.services = lib.mkIf transactions {
      "deploy-txn@" = untouched // {
        description = "Brokered deployment %i";
        onFailure = [ "deploy-txn-rollback@%i.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${engine} run %i";
          TimeoutStartSec = "20min";
        };
      };
      "deploy-txn-rollback@" = untouched // {
        description = "Undo of the brokered deployment %i";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${engine} rollback %i";
          TimeoutStartSec = "20min";
        };
      };
      deploy-txn-recover = untouched // {
        description = "End a brokered deployment that a restart interrupted";
        wantedBy = [ "multi-user.target" ];
        before = [ "sshd.service" ];
        after = [
          "local-fs.target"
          "systemd-tmpfiles-setup.service"
        ];
        unitConfig = {
          ConditionPathExists = "!${recovered}";
          RequiresMountsFor = [
            stateDir
            "/boot"
          ];
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStartPre = "${pkgs.coreutils}/bin/touch ${recovered}";
          ExecStart = "${engine} recover";
          TimeoutStartSec = "5min";
        };
      };
    };

    systemd.timers."deploy-txn-rollback@" = lib.mkIf transactions {
      description = "Time limit to confirm the brokered deployment %i";
      unitConfig.X-OnlyManualStart = true;
      timerConfig = {
        OnActiveSec = "${toString cfg.confirmDeadline}s";
        AccuracySec = "1s";
        Unit = "deploy-txn-rollback@%i.service";
      };
    };

    system.preSwitchChecks = lib.mkIf transactions {
      deployTxn = ''
        engine=/run/current-system/sw/bin/deploy-txn
        if [ -x "$engine" ]; then
          "$engine" check
        elif [ -e ${stateDir}/current.json ]; then
          echo "A deployment is open, but the running system has no deploy-txn to check it with. Restart the host to end it, or set NIXOS_NO_CHECK=1." >&2
          exit 1
        fi
      '';
    };

    systemd.tmpfiles.rules = [
      "d ${storedState} 0700 root root - -"
      "d ${storedState}/journal 0700 root root - -"
    ]
    ++ lib.optional transactions "d /nix/var/nix/gcroots/deploy-txn 0700 root root - -";
    environment.persistence."/persist".directories = lib.mkIf persisted [
      {
        directory = stateDir;
        user = "root";
        group = "root";
        mode = "0700";
      }
    ];

    security.audit.rules = lib.mkIf (!config.boot.isContainer) [
      "-w /etc/ssh/broker_ca -p wa -k ssh-keys"
      "-w /etc/ssh/broker_principals -p wa -k ssh-keys"
    ];
  };
}
