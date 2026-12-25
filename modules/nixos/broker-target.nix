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

  units = map (a: a.unit) cfg.unitActions;
  forbiddenUnits = [
    "alloy"
    "audit-rules-nixos"
    "auditd"
    "dbus"
    "dbus-broker"
    "deploy-txn"
    "firewall"
    "nftables"
    "sshd"
    "systemd-journald"
    "systemd-logind"
  ];
  baseName = unit: lib.head (lib.splitString "@" (lib.removeSuffix ".service" unit));
  forbidden = unit: lib.elem (baseName unit) forbiddenUnits || lib.hasPrefix "broker-" unit;
  declared = unit: config.systemd.services ? ${lib.removeSuffix ".service" unit};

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
        assertion = !lib.any forbidden units;
        message = "homelab.brokerTarget.unitActions names a unit that guards this host or belongs to the broker.";
      }
      {
        assertion = lib.all declared units;
        message = "homelab.brokerTarget.unitActions names a unit that ${hostName} doesn't have.";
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
    }
    // lib.mapAttrs' (
      name: _:
      lib.nameValuePair "ssh/broker_principals/${name}" {
        mode = "0444";
        text = "${name}-${hostName}\n";
      }
    ) accounts;

    services.openssh.extraConfig = lib.mkAfter authorities.matchBlock;

    networking.firewall.extraInputRules = lib.mkIf (node.networks ? mgmt) ''
      iifname "${topology.networks.mgmt.interface}" ip saddr ${topology.nodes.minz-home-nix-0.networks.mgmt.ip} tcp dport 22 accept
    '';

    systemd.tmpfiles.rules = [
      "d ${storedState} 0700 root root - -"
      "d ${storedState}/journal 0700 root root - -"
    ];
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
