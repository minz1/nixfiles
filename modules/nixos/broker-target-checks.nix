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
    publisherKeys = [ publisher ];
  };
  publisher = {
    id = "publisher-1";
    public_key = lib.concatStrings (lib.genList (_: "A") 43);
  };
  inherit (import ../lib/ssh-authorities.nix { inherit lib; }) caFile principals;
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
    "TrustedUserCAKeys, AuthorizedPrincipalsFile, AuthorizedPrincipalsCommand, or Match is set outside the broker's Match block" =
      map (settings: { services.openssh = { inherit settings; }; }) [
        { TrustedUserCAKeys = caFile; }
        { trustedusercakeys = caFile; }
        { AuthorizedPrincipalsFile = lib.mkForce principals; }
        { AuthorizedPrincipalsCommand = "/bin/echo broker-ops"; }
        { AuthorizedPrincipalsCommandUser = "nobody"; }
        { Match = "all"; }
        { Include = "/etc/ssh/more.conf"; }
      ]
      ++ map (extraConfig: { services.openssh = { inherit extraConfig; }; }) [
        "trustedusercakeys ${caFile}"
        "AuthorizedPrincipalsCommand /bin/echo broker-ops"
        "Include /etc/ssh/more.conf"
        "Match all\n  PermitTTY yes"
        "  match User broker-ops\n  PermitTTY yes"
        (lib.mkAfter sshdText)
        (lib.mkForce "TrustedUserCAKeys ${caFile}\nAuthorizedPrincipalsFile ${principals}")
        (lib.mkForce (lib.replaceStrings [ "broker-ops\n" ] [ "broker-ops,minz1\n" ] sshdText))
      ];
    "may have no other group".users.users.broker-ops.extraGroups = [ "wheel" ];
    "may run exactly one program with sudo" = map sudoRule [
      { users = [ "broker-ops" ]; }
      { users = [ "%broker-ops" ]; }
      { users = [ 1103 ]; }
      { users = [ "#1103" ]; }
      { users = [ "%#1103" ]; }
      { users = [ "ALL" ]; }
      { groups = [ "broker-deploy" ]; }
      { groups = [ 1102 ]; }
    ];
    "may not name the broker's users in extraConfig" =
      map (extraConfig: { security.sudo = { inherit extraConfig; }; })
        [
          "broker-deploy ALL=(ALL:ALL) NOPASSWD: ALL"
          "Defaults:broker-ops !authenticate"
          "ALL ALL=(ALL:ALL) NOPASSWD: ALL"
        ];
    "lists an action twice".homelab.brokerTarget.unitActions = [ action ];
    "guards this host" = [
      { homelab.brokerTarget.unitActions = [ (action // { unit = "sshd.service"; }) ]; }
      { homelab.brokerTarget.unitActions = [ (action // { unit = "deploy-txn-recover.service"; }) ]; }
      { homelab.brokerTarget.unitActions = [ (action // { unit = "deploy-txn-rollback@x.service"; }) ]; }
    ];
    "lists a key ID twice".homelab.brokerTarget.publisherKeys = [ publisher ];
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

  broker-target-sudoers =
    pkgs.runCommand "broker-target-sudoers"
      {
        nativeBuildInputs = [ enabled.security.sudo.package ];
        config = enabled.environment.etc.sudoers.source;
      }
      ''
        visudo -c -f "$config"
        grep -vE '^[[:space:]]*(#($|[^0-9])|$)' "$config" \
          | grep -E '^ALL[[:space:],]|broker-' \
          | sed -E 's/[[:space:]]+/ /g; s| /nix/store/[^ ]*/| |' > said
        diff said - <<'RULES'
        broker-deploy ALL=(root) NOPASSWD: broker-activate
        broker-ops ALL=(root) NOPASSWD: broker-unit
        RULES
        touch "$out"
      '';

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
