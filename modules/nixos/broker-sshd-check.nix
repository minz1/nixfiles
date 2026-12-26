{
  fingerprintFile,
  hosts,
  lib,
  pkgs,
  topology,
}:

let
  inherit (import ../lib/ssh-authorities.nix { inherit lib; }) caFile pamService principals;

  forgeHost = topology.services.git.host;
  obsHost = topology.services.loki.host;
  sampleHost = "minz-unifi-0";
  brokerUsers = [
    "broker-deploy"
    "broker-ops"
  ];
  addresses = [
    "10.10.0.16"
    "10.8.0.4"
    "203.0.113.7"
  ];

  brokered = host: host.config.homelab.brokerTarget.enable or false;

  noLogin =
    shell:
    let
      text = toString shell;
    in
    lib.hasInfix "nologin" text || lib.hasInfix "-shadow-" text || lib.hasSuffix "/false" text;

  wanted =
    name: host: user:
    let
      c = host.config;
      forgeUser = name == forgeHost && user == "git";
      common = {
        passwordauthentication = "no";
        kbdinteractiveauthentication = "no";
        hostbasedauthentication = "no";
        gssapiauthentication = "no";
        permitrootlogin = "no";
      };
    in
    common
    // (
      if brokered host && lib.elem user brokerUsers then
        {
          trustedusercakeys = caFile;
          authorizedprincipalsfile = principals;
          authorizedprincipalscommand = "none";
          authorizedkeysfile = "none";
          authorizedkeyscommand = "none";
          pamservicename = pamService;
        }
      else
        {
          trustedusercakeys = "none";
          authorizedprincipalsfile = "none";
          authorizedprincipalscommand = "none";
          authorizedkeysfile =
            if forgeUser then
              "%h/.ssh/authorized_keys"
            else
              "%h/.ssh/authorized_keys /etc/ssh/authorized_keys.d/%u";
          authorizedkeyscommand =
            if (c.homelab.opkssh.enable or false) && !forgeUser then
              "/run/opkssh/opkssh verify %u %k %t"
            else
              "none";
          pamservicename = "sshd";
        }
    );

  record =
    name: host:
    let
      c = host.config;
      loginUsers = lib.attrNames (lib.filterAttrs (_: u: !noLogin u.shell) c.users.users);
      users = lib.unique (
        loginUsers
        ++ brokerUsers
        ++ [
          "root"
          "stranger"
        ]
      );
    in
    {
      inherit name;
      sshd = "${c.services.openssh.package}/bin/sshd";
      config = "${c.environment.etc."ssh/sshd_config".source}";
      ports = lib.unique (c.services.openssh.ports ++ map (l: l.port) c.services.openssh.listenAddresses);
      users = map (user: {
        inherit user;
        want = lib.sort lib.lessThan (lib.mapAttrsToList (k: v: "${k} ${v}") (wanted name host user));
      }) users;
    };

  accountProblems =
    host:
    let
      c = host.config;
      inherit (c.security) sudo;
      mine = lib.optionals (brokered host) brokerUsers;
      wheel = lib.unique (
        lib.attrNames (
          lib.filterAttrs (_: u: u.group == "wheel" || lib.elem "wheel" u.extraGroups) c.users.users
        )
        ++ (c.users.groups.wheel.members or [ ])
      );
      extraLines = lib.filter (
        line: builtins.match "[[:space:]]*(#.*|Defaults.*)?" line == null || lib.hasPrefix "#include" line
      ) (lib.splitString "\n" sudo.extraConfig);
    in
    map (user: "${toString user} is in wheel") (lib.subtractLists [ "minz1" ] wheel)
    ++ map (user: "${user} has uid 0") (
      lib.attrNames (lib.filterAttrs (user: u: u.uid == 0 && user != "root") c.users.users)
    )
    ++ map (user: "a sudo rule names the user ${toString user}") (
      lib.subtractLists ([ "root" ] ++ mine) (lib.concatMap (r: r.users) sudo.extraRules)
    )
    ++ map (group: "a sudo rule names the group ${toString group}") (
      lib.subtractLists [ "wheel" ] (lib.concatMap (r: r.groups) sudo.extraRules)
    )
    ++ map (line: "sudo.extraConfig has '${line}'") extraLines
    ++ map (user: "${user} exists without homelab.brokerTarget") (
      lib.filter (user: c.users.users ? ${user} && !lib.elem user mine) brokerUsers
    )
    ++ lib.optionals (brokered host) (
      map (a: a.message) (
        lib.filter (a: !a.assertion && lib.hasInfix "homelab.brokerTarget" a.message) c.assertions
      )
    );

  fingerprintProblems =
    {
      keys,
      alerting,
      pinned,
    }:
    let
      open = keys != { };
    in
    lib.optional (open && alerting == null) "homelab.brokerAlerts.caFingerprint is not set"
    ++ lib.optional (open && pinned == null) "hosts/minz-pki-0/ssh_user_ca.fingerprint is missing"
    ++ lib.optional (
      alerting != null && pinned != alerting
    ) "homelab.brokerAlerts.caFingerprint differs from hosts/minz-pki-0/ssh_user_ca.fingerprint"
    ++ map (name: "${name} has no homelab.brokerTarget.caPublicKey") (
      lib.attrNames (lib.filterAttrs (_: key: key == null) keys)
    );

  keys = lib.mapAttrs (_: h: h.config.homelab.brokerTarget.caPublicKey) (
    lib.filterAttrs (_: brokered) hosts
  );
  pinned = if builtins.pathExists fingerprintFile then lib.fileContents fingerprintFile else null;

  problems =
    lib.concatLists (
      lib.mapAttrsToList (name: host: map (p: "${name}: ${p}") (accountProblems host)) hosts
    )
    ++ fingerprintProblems {
      inherit keys pinned;
      alerting = hosts.${obsHost}.config.homelab.brokerAlerts.caFingerprint;
    };

  plant = module: hosts.${sampleHost}.extendModules { modules = [ module ]; };

  caughtAccounts = {
    "is in wheel".users.users.planted = {
      isNormalUser = true;
      extraGroups = [ "wheel" ];
    };
    "has uid 0".users.users.planted = {
      isSystemUser = true;
      group = "root";
      uid = 0;
    };
    "names the user planted".security.sudo.extraRules = [
      {
        users = [ "planted" ];
        commands = [ "ALL" ];
      }
    ];
    "names the group planted".security.sudo.extraRules = [
      {
        groups = [ "planted" ];
        commands = [ "ALL" ];
      }
    ];
    "sudo.extraConfig has".security.sudo.extraConfig = "planted ALL=(ALL:ALL) NOPASSWD: ALL";
    "broker-ops exists without".users.users.broker-ops = {
      isNormalUser = true;
    };
  };
  missedAccounts = lib.attrNames (
    lib.filterAttrs (
      message: module: !lib.any (lib.hasInfix message) (accountProblems (plant module))
    ) caughtAccounts
  );

  print = "SHA256:${lib.concatStrings (lib.replicate 43 "a")}";
  opened = {
    keys.t = "key";
    alerting = print;
    pinned = print;
  };
  caughtFingerprints = {
    "caFingerprint is not set" = opened // {
      alerting = null;
    };
    "is missing" = opened // {
      pinned = null;
    };
    "differs from" = opened // {
      pinned = "SHA256:other";
    };
    "t has no homelab.brokerTarget.caPublicKey" = opened // {
      keys.t = null;
    };
  };
  missedFingerprints = lib.attrNames (
    lib.filterAttrs (
      message: given: !lib.any (lib.hasInfix message) (fingerprintProblems given)
    ) caughtFingerprints
  );

  target = {
    homelab.brokerTarget = {
      enable = true;
      caPublicKey = builtins.toFile "user_ca.pub" "";
    };
  };
  records =
    lib.mapAttrsToList (name: host: record name host // { bad = false; }) hosts
    ++ [ (record sampleHost (plant target) // { bad = false; }) ]
    ++
      map
        (
          module:
          record sampleHost hosts.${sampleHost}
          // {
            inherit (record sampleHost (plant module)) config;
            bad = true;
          }
        )
        [
          { services.openssh.settings.KbdInteractiveAuthentication = lib.mkForce true; }
          {
            services.openssh.extraConfig = lib.mkAfter ''
              Match User minz1
                TrustedUserCAKeys /etc/ssh/planted.pub
              Match all
            '';
          }
          {
            services.openssh.extraConfig = lib.mkAfter ''
              Match Address 10.10.0.16
                PasswordAuthentication yes
              Match all
            '';
          }
        ];
in
assert lib.assertMsg (problems == [ ]) "broker-sshd: ${lib.concatStringsSep "; " problems}";
assert lib.assertMsg (missedAccounts == [ ] && missedFingerprints == [ ])
  "broker-sshd: planted cases went unnoticed: ${
    lib.concatStringsSep ", " (missedAccounts ++ missedFingerprints)
  }";
pkgs.runCommand "broker-sshd"
  {
    nativeBuildInputs = [
      pkgs.jq
      pkgs.openssh
    ];
    records = builtins.toJSON records;
    keys = lib.mapAttrsToList (name: key: "${name} ${key}") keys;
    pinned = toString pinned;
    passAsFile = [ "records" ];
  }
  ''
    keywords='^(passwordauthentication|kbdinteractiveauthentication|hostbasedauthentication|gssapiauthentication|permitrootlogin|trustedusercakeys|authorizedprincipalsfile|authorizedprincipalscommand|authorizedkeysfile|authorizedkeyscommand|pamservicename) '

    judge() {
      local record=$1 sshd config user port addr wrong=0
      sshd=$(jq -r .sshd <<< "$record")
      config=$(jq -r .config <<< "$record")
      for user in $(jq -r '.users[].user' <<< "$record"); do
        jq -r --arg user "$user" '.users[] | select(.user == $user) | .want[]' <<< "$record" > want
        for port in $(jq -r '.ports[]' <<< "$record"); do
          for addr in ${toString addresses}; do
            "$sshd" -G -T -f "$config" -C "user=$user,host=lab,addr=$addr,laddr=10.10.0.2,lport=$port" > said
            grep -qi '^port ' said || {
              echo "sshd printed no settings for $user"
              wrong=1
            }
            grep -qi '^gssapiauthentication ' said || sed -i '/^gssapiauthentication /d' want
            grep -Ei "$keywords" said | sed 's/^[^ ]*/\L&/' | LC_ALL=C sort > got
            diff want got > difference || {
              echo "$(jq -r .name <<< "$record"): $user from $addr to port $port (< wanted, > sshd):"
              cat difference
              wrong=1
            }
          done
        done
      done
      return "$wrong"
    }

    status=0
    count=0
    while read -r one; do
      count=$((count + 1))
      if [ "$(jq .bad <<< "$one")" = true ]; then
        if judge "$one" > said-bad; then
          echo "a planted sshd_config went unnoticed" >&2
          status=1
        fi
      else
        judge "$one" >&2 || status=1
      fi
    done < <(jq -c '.[]' "$recordsPath")
    [ "$count" -eq ${toString (lib.length records)} ]

    same() {
      [ "$(ssh-keygen -l -f "$1" | cut -d ' ' -f 2)" = "$2" ]
    }
    ssh-keygen -q -t ed25519 -N "" -C planted -f planted
    ssh-keygen -q -t ed25519 -N "" -C other -f other
    print=$(ssh-keygen -l -f planted.pub | cut -d ' ' -f 2)
    same planted.pub "$print"
    if same other.pub "$print"; then
      echo "a different CA key matched the fingerprint" >&2
      status=1
    fi
    set -- $keys
    while [ "$#" -ge 2 ]; do
      same "$2" "$pinned" || {
        echo "$1: caPublicKey doesn't have the fingerprint $pinned" >&2
        status=1
      }
      shift 2
    done

    [ "$status" -eq 0 ]
    touch $out
  ''
