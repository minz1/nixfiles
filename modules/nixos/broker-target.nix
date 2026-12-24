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
  inherit (config.services.openssh) extraConfig settings;
  once = needle: text: lib.length (lib.splitString needle text) == 2;
  trustKeywords = [
    "authorizedprincipalsfile"
    "trustedusercakeys"
  ];
  globalTrust = lib.filter (
    key:
    lib.elem (lib.toLower key) trustKeywords
    && !lib.elem settings.${key} [
      null
      "none"
    ]
  ) (lib.attrNames settings);

  tokens = lib.concatMap (
    entry: if lib.isString entry then map lib.trim (lib.splitString "," entry) else [ entry ]
  );
  rulesNaming =
    name:
    let
      inherit (accounts.${name}) id;
      subjects = [
        "ALL"
        name
        "%${name}"
        id
        "#${toString id}"
        "%#${toString id}"
      ];
    in
    lib.concatMap (
      rule:
      lib.optionals (
        lib.intersectLists subjects (tokens (rule.users ++ rule.groups)) != [ ]
      ) rule.commands
    ) config.security.sudo.extraRules;
  commandOf = c: if lib.isString c then c else c.command;
  sudoText = config.security.sudo.extraConfig;
  onlyDefaults = lib.all (
    line:
    lib.any (prefix: lib.hasPrefix prefix (lib.trim line)) [
      "# "
      "Defaults"
    ]
    || lib.trim line == ""
  ) (lib.splitString "\n" sudoText);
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
          globalTrust == [ ]
          && once "\n${matchBlock}" "\n${extraConfig}\n"
          && lib.all (keyword: once keyword (lib.toLower extraConfig)) trustKeywords;
        message = "homelab.brokerTarget: TrustedUserCAKeys or AuthorizedPrincipalsFile is set outside the broker's Match block.";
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
          onlyDefaults
          && !lib.any (needle: lib.hasInfix needle sudoText) (
            names ++ map (a: toString a.id) (lib.attrValues accounts)
          );
        message = "homelab.brokerTarget: security.sudo.extraConfig may only hold Defaults that don't name the broker's users.";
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
