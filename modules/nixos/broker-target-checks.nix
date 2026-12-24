{
  assertionCheck,
  deniedHost,
  host,
  lib,
  pkgs,
}:

let
  action = {
    verb = "unit-start";
    unit = "drift-metrics.service";
  };
  open.homelab.brokerTarget = {
    enable = true;
    caPublicKey = builtins.toFile "user_ca.pub" "";
    unitActions = [ action ];
  };
  sudoRule = rule: {
    security.sudo.extraRules = [ (rule // { commands = [ "ALL" ]; }) ];
  };
  permissive.services.openssh.settings = {
    AcceptEnv = [ "LANG" ];
    KbdInteractiveAuthentication = lib.mkForce true;
  };
  enabled =
    (host.extendModules {
      modules = [
        open
        permissive
      ];
    }).config;
  failed = map (a: a.message) (lib.filter (a: !a.assertion) enabled.assertions);

  broker = {
    acceptenv = "none";
    authenticationmethods = "publickey";
    authorizedkeyscommand = "none";
    authorizedkeysfile = "none";
    authorizedprincipalsfile = "/etc/ssh/broker_principals/%u";
    disableforwarding = "yes";
    kbdinteractiveauthentication = "no";
    maxsessions = "1";
    permittty = "no";
    permituserrc = "no";
    pubkeyacceptedalgorithms = "ssh-ed25519-cert-v01@openssh.com";
    trustedusercakeys = "/etc/ssh/broker_ca/user_ca.pub";
  };
  everyoneElse = {
    acceptenv = "LANG";
    authorizedprincipalsfile = "none";
    disableforwarding = "no";
    kbdinteractiveauthentication = "yes";
    trustedusercakeys = "none";
  };
  wanted = {
    broker-deploy = broker;
    broker-ops = broker;
    minz1 = everyoneElse;
    root = everyoneElse;
    stranger = everyoneElse;
  };
  rows = lib.concatLists (
    lib.mapAttrsToList (
      user: lib.mapAttrsToList (keyword: value: "${user}\t${keyword}\t${value}")
    ) wanted
  );
in
{
  broker-target-assertions = assertionCheck "broker-target-assertions" host open {
    "needs homelab.brokerTarget.caPublicKey".homelab.brokerTarget.caPublicKey = lib.mkForce null;
    "TrustedUserCAKeys or AuthorizedPrincipalsFile is set outside".services.openssh.settings.TrustedUserCAKeys =
      "/etc/ssh/broker_ca/user_ca.pub";
    "AuthorizedPrincipalsFile is set outside".services.openssh.settings.AuthorizedPrincipalsFile =
      lib.mkForce "/etc/ssh/broker_principals/%u";
    "is set outside the broker's Match block".services.openssh.extraConfig =
      "trustedusercakeys /etc/ssh/broker_ca/user_ca.pub";
    "may have no other group".users.users.broker-ops.extraGroups = [ "wheel" ];
    "each of the broker's users may run" = sudoRule { users = [ "broker-ops" ]; };
    "of the broker's users may run exactly" = sudoRule { users = [ "%broker-ops" ]; };
    "the broker's users may run exactly one" = sudoRule { users = [ 1103 ]; };
    "users may run exactly one program" = sudoRule { groups = [ "broker-deploy" ]; };
    "may run exactly one program with sudo" = sudoRule { groups = [ 1102 ]; };
    "exactly one program with sudo" = sudoRule { users = [ "ALL" ]; };
    "security.sudo.extraConfig may only hold".security.sudo.extraConfig =
      "ALL ALL=(ALL:ALL) NOPASSWD: ALL";
    "Defaults that don't name the broker's users".security.sudo.extraConfig =
      "Defaults:broker-ops !authenticate";
    "lists an action twice".homelab.brokerTarget.unitActions = [ action ];
    "guards this host".homelab.brokerTarget.unitActions = [ (action // { unit = "sshd.service"; }) ];
    "doesn't have".homelab.brokerTarget.unitActions = [ (action // { unit = "ghost.service"; }) ];
  };

  broker-target-denied =
    assertionCheck "broker-target-denied" deniedHost { imports = [ ./broker-target.nix ]; }
      {
        "is a control-plane host or a device".homelab.brokerTarget = {
          enable = true;
          caPublicKey = builtins.toFile "user_ca.pub" "";
        };
      };

  broker-target-sshd =
    lib.throwIfNot (failed == [ ])
      "a host with homelab.brokerTarget on: ${lib.concatStringsSep "; " failed}"
      (
        pkgs.runCommand "broker-target-sshd"
          {
            nativeBuildInputs = [ enabled.services.openssh.package ];
            config = enabled.environment.etc."ssh/sshd_config".source;
            inherit rows;
            __structuredAttrs = true;
          }
          ''
            wrong=0
            for row in "''${rows[@]}"; do
              IFS=$'\t' read -r user keyword value <<< "$row"
              sshd -G -T -f "$config" -C "user=$user,host=lab,addr=10.8.0.5,laddr=10.10.0.2,lport=22" > said
              grep -qi '^port 22$' said
              got=$(sed -n "s/^$keyword //Ip" said)
              if [ "$got" != "$value" ]; then
                echo "$user: $keyword is '$got', want '$value'" >&2
                wrong=1
              fi
            done
            [ "$wrong" -eq 0 ]
            touch "$out"
          ''
      );
}
