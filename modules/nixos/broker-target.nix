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

  caFile = "/etc/ssh/broker_ca/user_ca.pub";
  principals = "/etc/ssh/broker_principals/%u";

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

  matchBlock = ''
    Match User ${lib.concatStringsSep "," names}
      TrustedUserCAKeys ${caFile}
      AuthorizedPrincipalsFile ${principals}
      AuthorizedPrincipalsCommand none
      AuthorizedKeysFile none
      AuthorizedKeysCommand none
      AuthenticationMethods publickey
      KbdInteractiveAuthentication no
      PubkeyAcceptedAlgorithms ssh-ed25519-cert-v01@openssh.com
      AcceptEnv none
      DisableForwarding yes
      PermitTTY no
      PermitUserRC no
      MaxSessions 1
    Match all
  '';
  authorities = import ../lib/ssh-authorities.nix { inherit lib; };
  inherit (config.services.openssh) extraConfig settings;
  around = lib.splitString "\n${matchBlock}" "\n${extraConfig}\n";
  others = lib.concatLines around;
  sudo = config.security.sudo;
  canonical =
    subject:
    let
      number = builtins.match "(%?#)0*([0-9]+)" subject;
    in
    if number == null then subject else lib.concatStrings number;
  subjectsOf =
    prefix: entry:
    map (subject: canonical (lib.trim subject)) (
      lib.splitString "," (prefix + (if lib.isInt entry then "#${toString entry}" else entry))
    );
  rulesNaming =
    name:
    let
      id = toString accounts.${name}.id;
      covering = [
        "ALL"
        name
        "%${name}"
        "#${id}"
        "%#${id}"
      ];
      subjects =
        rule: lib.concatMap (subjectsOf "") rule.users ++ lib.concatMap (subjectsOf "%") rule.groups;
    in
    lib.concatMap (
      rule: lib.optionals (lib.intersectLists covering (subjects rule) != [ ]) rule.commands
    ) sudo.extraRules;
  commandOf = c: if lib.isString c then c else c.command;

  squeeze =
    line:
    lib.concatStringsSep " " (
      lib.filter (w: lib.isString w && w != "") (builtins.split "[[:space:]]+" line)
    );
  sudoLines = lib.filter (line: line != "") (map squeeze (lib.splitString "\n" sudo.configFile));
  ownRules = lib.mapAttrsToList (name: a: "${name} ALL=(root) NOPASSWD: ${a.wrapper}") accounts;
  ids = lib.concatMapStringsSep "|" (a: toString a.id) (lib.attrValues accounts);
  namesBroker =
    line:
    lib.any (name: lib.hasInfix name line) names
    || builtins.match ".*#0*(${ids})([^0-9].*)?" line != null;
  defaultsRule = "Defaults([ \t]+[!a-z_]|[:>@!]).*";
  plainRule = "%?[a-z_][a-z0-9_-]* [A-Za-z0-9_.-]+=.*";
  harmless =
    line:
    !namesBroker line
    && !lib.hasInfix "\\" line
    && (
      lib.hasPrefix "# " line
      || builtins.match defaultsRule line != null
      || builtins.match plainRule line != null
    );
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
          && !authorities.heredocUnsafe extraConfig
          && lib.length around == 2
          && authorities.named others == [ ]
          && !authorities.hasMatch others;
        message = "homelab.brokerTarget: TrustedUserCAKeys, AuthorizedPrincipalsFile, AuthorizedPrincipalsCommand, or Match is set outside the broker's Match block, or extraConfig uses shell heredoc syntax.";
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
          && !lib.hasInfix "\r" sudo.configFile
          && lib.all (line: lib.elem line ownRules || harmless line) sudoLines
          && lib.all (rule: lib.count (line: line == rule) sudoLines == 1) ownRules;
        message = "homelab.brokerTarget: besides the broker's own rules, sudoers may only hold Defaults and plain rules for other users.";
      }
      {
        assertion = authorities.oneLine sudo.extraRules;
        message = "homelab.brokerTarget: security.sudo.extraRules holds a line break.";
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

    services.openssh.extraConfig = lib.mkAfter matchBlock;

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
