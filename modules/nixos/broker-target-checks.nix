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
  caFile = "/etc/ssh/broker_ca/user_ca.pub";
  principals = "/etc/ssh/broker_principals/%u";
  sshdText = enabled.services.openssh.extraConfig;
  sudoRule = rule: {
    security.sudo.extraRules = [ (rule // { commands = [ "ALL" ]; }) ];
  };
  permissive.services.openssh.settings = {
    AcceptEnv = [ "LANG" ];
    KbdInteractiveAuthentication = lib.mkForce true;
  };
  permissive.security.sudo.extraRules = [
    {
      users = [ "minz1" ];
      groups = [ "wheel" ];
      commands = [ "/run/current-system/sw/bin/true" ];
    }
  ];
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
    authorizedprincipalscommand = "none";
    authorizedprincipalsfile = principals;
    disableforwarding = "yes";
    kbdinteractiveauthentication = "no";
    maxsessions = "1";
    permittty = "no";
    permituserrc = "no";
    pubkeyacceptedalgorithms = "ssh-ed25519-cert-v01@openssh.com";
    trustedusercakeys = caFile;
  };
  everyoneElse = {
    acceptenv = "LANG";
    authorizedprincipalscommand = "none";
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
    "TrustedUserCAKeys, AuthorizedPrincipalsFile, AuthorizedPrincipalsCommand, or Match is set outside the broker's Match block, or extraConfig uses shell heredoc syntax" =
      map (settings: { services.openssh = { inherit settings; }; }) [
        { TrustedUserCAKeys = caFile; }
        { trustedusercakeys = caFile; }
        { AuthorizedPrincipalsFile = lib.mkForce principals; }
        { authorizedprincipalsfile = principals; }
        { AuthorizedPrincipalsCommand = "/bin/echo broker-ops"; }
        { authorizedprincipalscommand = "/bin/echo broker-ops"; }
        { AuthorizedPrincipalsCommandUser = "nobody"; }
        { Match = "all"; }
        { "TrustedUserCAKeys=${caFile}\n#x" = "y"; }
        { "TrustedUserCAKeys=${caFile} #" = "y"; }
        { "LogVerbose\nX11UseLocalhost" = "yes"; }
        { Banner = "/etc/issue\nTrustedUserCAKeys ${caFile}"; }
        { Banner = "/etc/issue\nAuthorizedPrincipalsCommand /bin/echo broker-ops"; }
        { Banner = "/etc/issue\nMaxSessions 9"; }
        { Banner = "/etc/issue\r"; }
        { AcceptEnv = lib.mkForce [ "LANG\nAuthorizedPrincipalsFile ${principals}" ]; }
        { Include = "/etc/ssh/more.conf"; }
      ]
      ++ map (extraConfig: { services.openssh = { inherit extraConfig; }; }) [
        "trustedusercakeys ${caFile}"
        "AuthorizedPrincipalsCommand /bin/echo broker-ops"
        "authorizedprincipalscommand /bin/echo broker-ops"
        "Include /etc/ssh/more.conf"
        "TrustedUserCAKey\${x}s ${caFile}"
        "TrustedUserCAKey\\\ns ${caFile}"
        "TrustedUserCAKey`true`s ${caFile}"
        "EOL\necho TrustedUserCAKeys ${caFile}\ncat <<EOL"
        "EOL"
        "Match all\n  PermitTTY yes"
        "  match User broker-ops\n  PermitTTY yes"
        (lib.mkAfter sshdText)
        (lib.mkForce "TrustedUserCAKeys ${caFile}\nAuthorizedPrincipalsFile ${principals}")
        (lib.mkForce (lib.replaceStrings [ "Match User" ] [ "# Match User" ] sshdText))
        (lib.mkForce (lib.replaceStrings [ "broker-ops\n" ] [ "broker-ops,minz1\n" ] sshdText))
        (lib.mkForce (lib.replaceStrings [ "AuthorizedPrincipalsCommand none\n" ] [ "" ] sshdText))
        (lib.mkForce (lib.replaceStrings [ "Match all" ] [ "" ] sshdText))
      ];
    "may have no other group".users.users.broker-ops.extraGroups = [ "wheel" ];
    "may run exactly one program with sudo" = map sudoRule [
      { users = [ "broker-ops" ]; }
      { users = [ "%broker-ops" ]; }
      { users = [ 1103 ]; }
      { users = [ "#1103" ]; }
      { users = [ "%#1103" ]; }
      { users = [ "#01102" ]; }
      { users = [ "%#0001103" ]; }
      { users = [ "ALL" ]; }
      { users = [ "ALL, !root" ]; }
      { users = [ "minz1,broker-deploy" ]; }
      { groups = [ "broker-deploy" ]; }
      { groups = [ 1102 ]; }
      { groups = [ "wheel, broker-deploy" ]; }
      { groups = [ "wheel,ALL" ]; }
      { groups = [ "#01102" ]; }
    ];
    "sudoers may only hold Defaults and plain rules for other users" =
      map (configFile: { security.sudo = { inherit configFile; }; }) [
        "broker-deploy ALL=(ALL:ALL) NOPASSWD: ALL"
        "%broker-ops ALL=(ALL:ALL) NOPASSWD: ALL"
        "#1102 ALL=(ALL:ALL) NOPASSWD: ALL"
        "#01102 ALL=(ALL:ALL) NOPASSWD: ALL"
        "%#0001103 ALL=(ALL:ALL) NOPASSWD: ALL"
        "ALL ALL=(ALL:ALL) NOPASSWD: ALL"
        "minz1, ALL ALL=(ALL:ALL) NOPASSWD: ALL"
        "minz1 , ALL ALL=(ALL:ALL) NOPASSWD: ALL"
        "DefaultsFoo, ALL ALL=(ALL:ALL) NOPASSWD: ALL"
        "broker\\x2dops ALL=(ALL:ALL) NOPASSWD: ALL"
        "User_Alias EVERYONE = ALL"
        "@include /etc/sudoers.more"
        "#include /etc/sudoers.more"
        "minz1 ALL=(ALL:ALL) ALL\r"
        (lib.mkForce "root ALL=(ALL:ALL) ALL")
        (lib.mkAfter enabled.security.sudo.configFile)
      ]
      ++ map (extraConfig: { security.sudo = { inherit extraConfig; }; }) [
        "ALL ALL=(ALL:ALL) NOPASSWD: ALL"
        "DefaultsFoo, ALL ALL=(ALL:ALL) NOPASSWD: ALL"
        "Defaults , ALL ALL=(ALL:ALL) NOPASSWD: ALL"
        "Defaults:broker-ops !authenticate"
        "Defaults:#1102 !authenticate"
        "Defaults:%#01103 !authenticate"
      ]
      ++ map sudoRule [
        {
          users = [ "DefaultsFoo" ];
          host = ", ALL ALL";
        }
        {
          users = [ "Defaults" ];
          host = ", ALL ALL";
        }
        {
          users = [ "minz1" ];
          host = ", ALL ALL";
        }
      ];
    "security.sudo.extraRules holds a line break" =
      map (rule: { security.sudo.extraRules = [ ({ commands = [ "/bin/true" ]; } // rule) ]; })
        [
          { users = [ "minz1 ALL=(ALL) ALL\nbroker-deploy" ]; }
          { groups = [ "wheel ALL=(ALL) ALL\nbroker-deploy" ]; }
          {
            users = [ "minz1" ];
            commands = [ "/bin/true\nbroker-deploy ALL=(ALL:ALL) NOPASSWD: ALL" ];
          }
          {
            users = [ "minz1" ];
            commands = [ { command = "/bin/true\nbroker-deploy ALL=(ALL:ALL) NOPASSWD: ALL"; } ];
          }
          {
            users = [ "minz1" ];
            host = "ALL=(ALL) ALL\nbroker-deploy ALL";
          }
          {
            users = [ "minz1" ];
            runAs = "ALL) ALL\nbroker-deploy ALL=(ALL";
          }
          {
            users = [ "minz1" ];
            commands = [ "/bin/true\r" ];
          }
        ];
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
