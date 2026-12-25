{
  authorities,
  failClosed,
  identities,
  isolation,
  lib,
  nixosConfigurations,
  parity,
}:
let
  missing =
    kind: said: wanted:
    let
      bare = map builtins.unsafeDiscardStringContext;
    in
    map (w: "planted ${kind} went unnoticed: ${w}") (
      lib.filter (w: !lib.any (lib.hasInfix w) (bare said)) (bare wanted)
    );
  spurious = kind: map (m: "${kind} fired without cause: ${m}");
  with' = host: module: nixosConfigurations.${host}.extendModules { modules = [ module ]; };
  unset = lib.mkOption {
    type = lib.types.raw;
    default = null;
  };

  baseHost = "minz-unifi-0";
  base = nixosConfigurations.${baseHost};
  oldKey = "ssh-ed25519 ${lib.last failClosed.oldSshCa}";
  labPublic = identities.ssh.user-ca.public;

  compare =
    allowed: module:
    parity.compare {
      name = baseHost;
      production = base.config;
      lab = (with' baseHost module).config;
      inherit allowed;
    };
  differences = compare [ ] {
    networking.firewall.allowedTCPPorts = [ 9444 ];
    networking.firewall.interfaces.enp6s0.allowedTCPPorts = [ 9444 ];
    networking.firewall.extraCommands = "iptables -A nixos-fw -p tcp --dport 9444 -j nixos-fw-accept";
    networking.firewall.extraInputRules = "tcp dport 9444 accept";
    networking.nftables.enable = lib.mkForce true;
    networking.nftables.tables.planted = {
      family = "inet";
      content = "";
    };
    security.audit.rules = [ "-w /planted -p wa" ];
    security.sudo.extraRules = [ { users = [ "planted" ]; } ];
    services.caddy.settings.planted = true;
    services.openssh.settings.PermitRootLogin = lib.mkForce "yes";
    systemd.sockets.planted.listenStreams = [ "9444" ];
    users.users.root.openssh.authorizedKeys.keyFiles = [ plantedFiles.user ];
    systemd.services.caddy.serviceConfig.PlantedSetting = true;
  };
  brokerHost = nixosConfigurations.${failClosed.brokerHost};
  brokerCompared =
    exec:
    let
      real = brokerHost.config.systemd.services.broker.serviceConfig.ExecStart;
    in
    {
      name = failClosed.brokerHost;
      production = brokerHost.config;
      lab =
        (with' failClosed.brokerHost {
          systemd.services.broker.serviceConfig.ExecStart = lib.mkForce (exec real);
        }).config;
      allowed = [ configEntry ];
    };
  configEntry = {
    path = [
      "brokerConfig"
      "passkeys"
    ];
    side = "both";
  };
  otherConfig = brokerCompared (
    builtins.replaceStrings [ (failClosed.configOf brokerHost) ] [ "${brokerJson}" ]
  );
  configPaths = map (c: { inherit (c) lab production; }) (parity.configs otherConfig);
  stale = compare [
    {
      path = [ "timesyncd" ];
      side = "both";
    }
  ] { };

  declared = nixosConfigurations.minz-pki-0.options.homelab;
  openPki = with' "minz-pki-0" ({
    options.homelab =
      lib.optionalAttrs (!(declared ? brokerTarget)) {
        brokerTarget = {
          enable = unset;
          confirmDeadline = unset;
          unitActions = unset;
          releaseSigners = unset;
          publisherKeys = unset;
          planted = unset;
        };
      }
      // lib.optionalAttrs (!(declared ? brokerCa)) {
        brokerCa = {
          enable = unset;
          allowOps = unset;
          allowActivate = unset;
        };
      }
      // lib.optionalAttrs (!(declared ? closurePublisher)) {
        closurePublisher = {
          enable = unset;
          upstreamCacheUrl = unset;
          upstreamPublicKey = unset;
        };
      };
    config = {
      homelab.brokerTarget = {
        enable = lib.mkForce true;
        confirmDeadline = lib.mkForce 20;
        unitActions = lib.mkForce [ "planted" ];
        releaseSigners = lib.mkForce [ "planted" ];
        publisherKeys = lib.mkForce [ "planted" ];
      };
      homelab.brokerCa = {
        enable = lib.mkForce true;
        allowOps = lib.mkForce true;
        allowActivate = lib.mkForce true;
      };
      homelab.brokerEvidence.enable = lib.mkForce true;
      homelab.closurePublisher = {
        enable = lib.mkForce true;
        upstreamCacheUrl = lib.mkForce "https://planted.example";
        upstreamPublicKey = lib.mkForce "planted";
      };
      networking.firewall.extraCommands = "iptables -A nixos-fw -p tcp --dport 9444 -j nixos-fw-accept";
      users.users.broker-ops = {
        isSystemUser = true;
        group = "nogroup";
      };
      users.users.root.openssh.authorizedKeys.keys = [ oldKey ];
      services.openssh.extraConfig = "TrustedUserCAKeys /etc/ssh/planted.pub";
      services.step-ca.settings.ssh = { };
      services.step-ca.settings.authority.provisioners = lib.mkForce [ { type = "JWK"; } ];
      environment.etc."deploy-txn/config.json".text = "{}";
      environment.etc."planted-fingerprint".text = lib.head failClosed.oldSshCa;
      nix.settings.trusted-public-keys = [ "broker-deploy-1:planted" ];
      systemd.services.broker-evidence = { };
      systemd.services.deploy-txn = { };
    };
  });
  pkiPhases = {
    "4" = [
      "homelab.brokerCa.enable is on"
      "homelab.brokerTarget.enable is on"
      "homelab.brokerEvidence.enable is on"
      "there is a broker-evidence unit"
      "there is a broker-* user"
      "port 9444 is open or served"
      "step-ca has a provisioner other than ACME"
      "step-ca has an SSH CA"
      "sshd trusts a user CA"
    ];
    "5" = [
      "homelab.brokerCa.allowOps is on"
      "homelab.brokerTarget.unitActions isn't empty"
    ];
    "6" = [
      "homelab.brokerCa.allowActivate is on"
      "there are release signers"
      "there are publisher keys"
      "homelab.closurePublisher.enable is on"
      "there is a deploy-txn unit"
      "there is a deploy-txn configuration"
      "Nix trusts the broker's cache"
    ];
  };
  pkiAlways = [
    "the old SSH user CA ${lib.head failClosed.oldSshCa}"
    "the old SSH user CA ${lib.last failClosed.oldSshCa}"
    "homelab.brokerTarget.confirmDeadline isn't 300"
    "homelab.closurePublisher.upstreamCacheUrl isn't"
    "homelab.closurePublisher.upstreamPublicKey isn't"
    "homelab.brokerTarget.planted is new"
    "minz-pki-0: services.openssh.extraConfig names TrustedUserCAKeys"
    "a denied host has homelab.brokerTarget.enable"
  ];
  judge =
    name: host: rollout:
    failClosed.violations {
      inherit rollout;
      hosts.${name} = host;
    };
  pkiCases = lib.concatLists (
    lib.mapAttrsToList (
      phase: wanted:
      let
        opened = lib.toInt phase;
        early = judge "minz-pki-0" openPki (opened - 1);
        late = judge "minz-pki-0" openPki opened;
      in
      missing "switch before phase ${phase}" early (map (w: "${w} before phase ${phase}") wanted)
      ++ spurious "phase ${phase}" (lib.filter (lib.hasSuffix "before phase ${phase}") late)
    ) pkiPhases
  );

  egressTable =
    pairs: last:
    { lib, ... }:
    {
      networking.nftables.enable = lib.mkForce true;
      users.groups.broker.gid = lib.mkDefault 903;
      users.users.broker = {
        isSystemUser = true;
        uid = lib.mkForce 903;
        group = "broker";
      };
      networking.nftables.tables.broker-egress = {
        family = "inet";
        content = ''
          chain output {
            type filter hook output priority filter; policy accept;
            meta skuid 903 jump broker
          }
          chain broker {
            ct state established,related accept
            oifname "lo" accept
            ip daddr . tcp dport { ${lib.concatStringsSep ", " pairs} } accept
            ${last}
          }
        '';
      };
    };
  reject = "counter reject with icmpx admin-prohibited";
  signIn = "10.10.0.3 . 443";
  ntfy = "10.10.0.6 . 443";
  broker = module: judge failClosed.brokerHost (with' "minz-runner-0" module);
  goodBroker = {
    imports = [
      (egressTable [
        signIn
        ntfy
      ] reject)
    ];
    systemd.sockets.broker-ui.listenStreams = [ "10.10.0.16:443" ];
    systemd.services.broker.serviceConfig = {
      ExecStart = lib.mkDefault "/bin/minz-broker --config ${brokerJson}";
      User = "broker";
    };
  };
  brokerJson = builtins.toFile "broker.json" "{}";
  starting = exec: {
    config.systemd.services.broker.serviceConfig = lib.optionalAttrs (exec != null) {
      ExecStart = exec;
    };
  };
  configs = {
    accepted = [
      "/bin/minz-broker --config ${brokerJson}"
      "/bin/minz-broker -config ${brokerJson}"
      "/bin/minz-broker --config=${brokerJson}"
      "/bin/minz-broker -config=${brokerJson}"
      " /bin/minz-broker\t--config   ${brokerJson} "
      [
        ""
        "/bin/minz-broker --config=${brokerJson}"
      ]
      [
        "/bin/minz-broker --config /etc/broker.json"
        " "
        "/bin/minz-broker --config ${brokerJson}"
      ]
    ];
    refused = [
      null
      ""
      "/bin/minz-broker"
      "/bin/minz-broker --config"
      "/bin/minz-broker --config="
      "/bin/minz-broker --config /etc/broker.json"
      "/bin/minz-broker --config=/etc/broker.json"
      "/bin/minz-broker --config ${builtins.storeDir}/"
      "/bin/minz-broker --config ${builtins.storeDir}//etc/broker.json"
      "/bin/minz-broker --config ${builtins.storeDir}/../../etc/broker.json"
      "/bin/minz-broker --configuration=${brokerJson}"
      "/bin/minz-broker --config ${brokerJson} --config=${brokerJson}"
      "/bin/minz-broker\t--config\t${brokerJson}  --config\t/etc/broker.json"
      "/bin/minz-broker --config ${brokerJson} --verbose"
      "/bin/minz-broker --config ${brokerJson} extra"
      "/bin/minz-broker --verbose --config ${brokerJson}"
      "/bin/minz-broker --label --config ${brokerJson}"
      "/bin/minz-broker --config ${brokerJson} --label x --config /etc/broker.json"
      "/bin/minz-broker -- --config ${brokerJson}"
      "/bin/minz-broker - --config ${brokerJson}"
      "/bin/minz-broker serve --config ${brokerJson}"
      "/bin/minz-broker \"--config=${brokerJson}\""
      "/bin/minz-broker '--config' ${brokerJson}"
      "/bin/minz-broker --config \"${brokerJson}\""
      "/bin/minz-broker --config=${brokerJson}'/../x'"
      "/bin/minz-broker --config=${brokerJson}\\x20--config=/etc/broker.json"
      "/bin/minz-broker --config ${brokerJson} $EXTRA_ARGS"
      "/bin/minz-broker --config=${brokerJson}\${EXTRA}"
      "/bin/minz-broker --config=${brokerJson}%i"
      "/bin/minz-broker%i --config ${brokerJson}"
      "minz-broker --config ${brokerJson}"
      "/bin/minz-broker --config ${brokerJson}\nExecStart="
      "/bin/minz-broker --config ${brokerJson}\r"
      [
        "/bin/old\nUser=root"
        ""
        "/bin/minz-broker --config ${brokerJson}"
      ]
      [
        "/bin/old\r"
        ""
        "/bin/minz-broker --config ${brokerJson}"
      ]
      [
        "\n"
        "/bin/minz-broker --config ${brokerJson}"
      ]
      [
        "/bin/old \\"
        ""
        "/bin/minz-broker --config ${brokerJson}"
      ]
      [
        "\\"
        "/bin/minz-broker --config ${brokerJson}"
      ]
      [ ]
      [
        "/bin/minz-broker --config ${brokerJson}"
        ""
      ]
      [
        "/bin/minz-broker --config ${brokerJson}"
        ""
        "/bin/minz-broker"
      ]
      [
        "/bin/minz-broker --config ${brokerJson}"
        "/bin/minz-broker"
      ]
      [
        "/bin/minz-broker --config ${brokerJson}"
        "/bin/minz-broker --config ${brokerJson}"
      ]
    ]
    ++ map (prefix: "${prefix}/bin/minz-broker --config ${brokerJson}") [
      "@"
      "-"
      "+"
      "!"
      "!!"
      ":"
      "|"
      "+-"
    ]
    ++ [ "@/bin/minz-broker minz-broker --config ${brokerJson}" ];
  };
  configCases =
    map (e: "a good --config was refused: ${builtins.toJSON e}") (
      lib.filter (e: failClosed.configOf (starting e) != brokerJson) configs.accepted
    )
    ++ map (e: "planted ExecStart went unnoticed: ${builtins.toJSON e}") (
      lib.filter (e: failClosed.configOf (starting e) != null) configs.refused
    );
  mutedBroker = {
    imports = [ goodBroker ];
    networking.nftables.tables.broker-egress = {
      enable = false;
      family = lib.mkForce "ip";
    };
    systemd.services.broker.serviceConfig.ExecStart = "/bin/minz-broker";
  };
  good = with' "minz-runner-0" goodBroker;
  goodRules = good.config.networking.nftables.tables.broker-egress.content;
  hook = "type filter hook output priority filter; policy accept;";
  ruled =
    content:
    judge failClosed.brokerHost {
      inherit (good) options;
      config = lib.recursiveUpdate good.config {
        networking.nftables.tables.broker-egress.content = content;
      };
    } 1;
  ruleCases =
    spurious "unchanged rules" (ruled goodRules)
    ++ missing "missing hook" (ruled (builtins.replaceStrings [ hook ] [ "" ] goodRules)) [
      "broker-egress lacks the line ${hook}"
      "broker-egress doesn't start with a hooked output chain"
    ]
    ++ missing "misplaced hook" (ruled (
      builtins.replaceStrings [ hook "chain broker {" ] [ "" "chain broker {\n${hook}" ] goodRules
    )) [ "broker-egress doesn't start with a hooked output chain" ]
    ++
      missing "renamed chain"
        (ruled (builtins.replaceStrings [ "chain output {" ] [ "chain other {" ] goodRules))
        [
          "broker-egress lacks the line chain output {"
        ]
    ++
      lib.concatMap
        (
          content:
          missing "empty table ${builtins.toJSON content}" (ruled content) [
            "broker-egress lacks the line chain broker {"
            "broker-egress lacks 10.10.0.3 . tcp . 443"
            "broker-egress doesn't end in a reject"
          ]
        )
        [
          ""
          "}"
          "\n  \n"
        ];
  identityCases =
    lib.concatMap
      (
        { service, wanted }:
        missing "service ${builtins.toJSON service}" (judge failClosed.brokerHost {
          inherit (good) options;
          config = lib.recursiveUpdate good.config { systemd.services.broker.serviceConfig = service; };
        } 1) [ wanted ]
      )
      (
        map
          (User: {
            service = { inherit User; };
            wanted = "broker.service doesn't run as the user";
          })
          [
            null
            ""
            "root"
            [
              "broker"
              "root"
            ]
          ]
        ++
          map
            (DynamicUser: {
              service = { inherit DynamicUser; };
              wanted = "broker.service has DynamicUser";
            })
            [
              true
              "yes"
            ]
      );
  apiBroker = {
    imports = [ goodBroker ];
    networking.firewall.extraInputRules = "ip saddr 10.8.0.4 tcp dport 8443 accept";
    systemd.sockets.broker-api.listenStreams = [ "10.10.0.16:8443" ];
  };
  apiMessages = [
    "there is a broker-api unit before phase 3"
    "port 8443 is open or served before phase 3"
  ];
  openBrokerApi = with' failClosed.brokerHost {
    homelab.broker = {
      apiListener = true;
      api = {
        clientCaFile = plantedFiles.certificate;
        identities = [
          {
            uri = "spiffe://minz1.com/agent/minz-desktop";
            source = "10.8.0.4";
          }
        ];
        publisherKeys = [ identities.publishers.manifest ];
      };
    };
  };
  openBrokerApiMessages = [
    "homelab.broker.apiListener is on before phase 3"
    "homelab.broker.api.clientCaFile is set before phase 3"
    "homelab.broker.api.identities isn't empty before phase 3"
    "homelab.broker.api.publisherKeys isn't empty before phase 3"
    "there is a broker-api unit before phase 3"
    "port 8443 is open or served before phase 3"
  ];
  openObsApiAlert = with' "minz-obs-0" {
    homelab.brokerAlerts.apiAuthFailed = true;
  };
  obsApiAlertMessage = "homelab.brokerAlerts.apiAuthFailed is on before phase 3";
  wideEgress = broker (egressTable [
    signIn
    "10.10.0.8 . 9443"
  ] "accept") 1;
  onlyBroker = lib.filter (lib.hasInfix "broker-egress");

  desktop = with' "minz-desktop" {
    homelab.agentHost.allowedEndpoints = [
      {
        address = "10.10.0.16";
        port = 8443;
      }
    ];
  };
  desktopApi = with' "minz-desktop" {
    homelab.agentHost.allowBrokerApi = true;
  };
  hasEndpoints = nixosConfigurations.minz-desktop.options.homelab.agentHost ? allowedEndpoints;
  desktopMessage = "homelab.agentHost.allowedEndpoints reaches 10.10.0.16:8443 before phase 3";
  desktopApiMessages = [
    "homelab.agentHost.allowBrokerApi is on before phase 3"
    desktopMessage
  ];

  closedFiles = {
    rollout = 1;
    passkeys = [ ];
    sopsPolicy = "\nBROKER_READABLE = ()\n";
    sopsRules = "";
    agentCa = false;
  };
  openFiles = {
    passkeys = [ { } ];
    sopsPolicy = "\nBROKER_READABLE = (\"secrets/minz-unifi-0.yaml\",)\n";
    sopsRules = "&minz-broker-0-rpc";
    agentCa = true;
  };

  plantedFiles =
    lib.genAttrs
      [
        "authority"
        "certificate"
        "known"
        "root"
        "ssh"
        "trusted"
        "user"
      ]
      (
        place:
        builtins.toFile "planted" ''
          ${labPublic} ${place}
          ${oldKey} ${place}
        ''
      );
  runtimeFile = with' baseHost {
    environment.etc."ssh/planted".source = "/run/planted.pub";
    services.openssh.settings.TrustedUserCAKeys = "/run/planted-ca.pub";
    services.openssh.settings.trustedUserCaKeys = "/run/planted-ca.pub";
    services.openssh.extraConfig = "  trustedusercakeys=/run/planted-ca.pub";
  };
  runtimeMessages = [
    "the key file /run/planted.pub isn't in the Nix store"
    "the key file /run/planted-ca.pub isn't in the Nix store"
    "services.openssh.extraConfig names TrustedUserCAKeys"
    "services.openssh.settings holds \"TrustedUserCAKeys\""
    "services.openssh.settings holds \"trustedUserCaKeys\""
  ];

  targetHost = with' baseHost {
    homelab.brokerTarget = {
      enable = true;
      caPublicKey = plantedFiles.authority;
    };
  };
  targetText = targetHost.config.services.openssh.extraConfig;
  brokerCa = "/etc/ssh/broker_ca/user_ca.pub";
  targetTrust =
    enable: extraConfig:
    authorities.hiddenTrust {
      planted.config = {
        homelab.brokerTarget = { inherit enable; };
        services.openssh = {
          inherit extraConfig;
          settings = { };
        };
      };
    };
  settingsTrust =
    settings:
    authorities.hiddenTrust {
      planted.config.services.openssh = {
        inherit settings;
        extraConfig = "";
      };
    };
  settingsCases =
    spurious "harmless sshd settings" (settingsTrust {
      AcceptEnv = [ "LANG" ];
      AuthorizedPrincipalsCommand = "none";
      AuthorizedPrincipalsFile = "none";
      Banner = null;
      PermitRootLogin = "no";
      TrustedUserCAKeys = null;
      UsePAM = true;
    })
    ++
      lib.concatMap
        (
          settings:
          missing "sshd settings ${builtins.toJSON settings}" (settingsTrust settings) [
            "services.openssh.settings holds "
          ]
        )
        [
          { Banner = "/etc/issue\nTrustedUserCAKeys ${brokerCa}"; }
          { Banner = "/etc/issue\nAuthorizedPrincipalsCommand /bin/echo broker-ops"; }
          { Banner = "/etc/issue\nMaxSessions 9"; }
          { Banner = "/etc/issue\r"; }
          { AcceptEnv = [ "LANG\nAuthorizedPrincipalsFile /etc/ssh/broker_principals/%u" ]; }
          { "TrustedUserCAKeys=${brokerCa}\n#x" = "y"; }
          { "TrustedUserCAKeys=${brokerCa} #" = "y"; }
          { "LogVerbose\nX11UseLocalhost" = "yes"; }
          { AuthorizedPrincipalsFile = "/etc/ssh/broker_principals/%u"; }
          { AuthorizedPrincipalsCommand = "/bin/echo broker-ops"; }
          { authorizedprincipalscommand = "/bin/echo broker-ops"; }
          { AuthorizedPrincipalsCommandUser = "nobody"; }
          { Match = "all"; }
          { Nested."a\nb" = "c"; }
          { Include = "/etc/ssh/more.conf"; }
        ];
  changed = from: to: builtins.replaceStrings [ from ] [ to ] targetText;
  targetCases =
    spurious "the broker's target" (
      authorities.hiddenTrust { ${baseHost} = targetHost; }
      ++ authorities.unreadable { ${baseHost} = targetHost; }
    )
    ++
      lib.concatMap
        ({ kind, said }: missing kind said [ "services.openssh.extraConfig names TrustedUserCAKeys" ])
        (
          lib.mapAttrsToList (kind: said: { inherit kind said; }) {
            "Match block of a disabled target" = targetTrust false targetText;
            "Match block for more users" = targetTrust true (changed "broker-ops\n" "broker-ops,minz1\n");
            "Match block without AuthorizedPrincipalsCommand none" = targetTrust true (
              changed "AuthorizedPrincipalsCommand none\n" ""
            );
            "Match block without an end" = targetTrust true (changed "Match all" "");
            "commented Match line" = targetTrust true (changed "Match User" "# Match User");
            "commented Match line alone" =
              targetTrust true "# Match User broker-deploy,broker-ops\n  TrustedUserCAKeys ${brokerCa}\n";
            "commented copy of the Match block" = targetTrust true (
              targetText + changed "Match User" "# Match User"
            );
            "second Match block" = targetTrust true (targetText + targetText);
            "second Match block further down" = targetTrust true "${targetText}\n${targetText}";
            "trust for every user" = targetTrust true "TrustedUserCAKeys ${brokerCa}\n${targetText}";
          }
        )
    ++
      lib.concatMap
        (
          { kind, said }:
          missing kind said [ "services.openssh.extraConfig names AuthorizedPrincipalsCommand" ]
        )
        (
          lib.mapAttrsToList (kind: said: { inherit kind said; }) {
            "AuthorizedPrincipalsCommand on disabled target" =
              targetTrust false "AuthorizedPrincipalsCommand /bin/echo broker-ops";
            "AuthorizedPrincipalsCommand outside Match block" =
              targetTrust true "AuthorizedPrincipalsCommand /bin/echo broker-ops\n${targetText}";
          }
        )
    ++
      lib.concatMap
        (
          { kind, said }:
          missing kind said [ "services.openssh.extraConfig contains shell heredoc syntax" ]
        )
        (
          lib.mapAttrsToList (kind: said: { inherit kind said; }) {
            "heredoc parameter expansion" = targetTrust false "TrustedUserCAKey\${x}s ${brokerCa}";
            "heredoc line continuation" = targetTrust false "TrustedUserCAKey\\\ns ${brokerCa}";
            "heredoc backtick expansion" = targetTrust false "TrustedUserCAKey`true`s ${brokerCa}";
            "heredoc standalone EOL" = targetTrust false "EOL\necho TrustedUserCAKeys ${brokerCa}\ncat <<EOL";
            "heredoc expansion on enabled target" =
              targetTrust true "TrustedUserCAKey\${x}s ${brokerCa}\n${targetText}";
          }
        )
    ++ missing "earlier Match block" (targetTrust true "Match all\n  PermitTTY yes\n${targetText}") [
      "services.openssh.extraConfig has a Match block outside the broker's Match block"
    ]
    ++ missing "unmanaged CA file" (authorities.unreadable {
      ${baseHost} = targetHost.extendModules {
        modules = [ { environment.etc."ssh/broker_ca/user_ca.pub".enable = lib.mkForce false; } ];
      };
    }) [ "the key file ${brokerCa} isn't in the Nix store" ];

  trusting = path: {
    planted.config = {
      environment.etc.planted = {
        enable = true;
        target = "ssh-authority";
        source = plantedFiles.trusted;
      };
      programs.ssh.knownHosts = { };
      security.pki.certificateFiles = [ ];
      services.openssh.settings.TrustedUserCAKeys = path;
      users.users = { };
    };
  };
  trustCases =
    lib.concatMap
      (path: missing "user CA" (authorities.unreadable (trusting path)) [ "the key file ${path} isn't" ])
      [
        "/run/planted.pub"
        "/etc/ssh/undeclared.pub"
        "/etc/../run/planted.pub"
        "${builtins.storeDir}/../etc/hosts"
        "${builtins.storeDir}/planted/.."
        "${builtins.storeDir}/"
        "${builtins.storeDir}//etc/hosts"
        "${builtins.storeDir}/."
        "planted.pub"
      ]
    ++
      lib.concatMap
        (
          path:
          spurious "trust in ${builtins.toJSON path}" (authorities.unreadable (trusting path))
          ++ lib.optional (
            authorities.files (trusting path) != [ ]
          ) "trust in ${builtins.toJSON path} yields key files"
        )
        [
          null
          "none"
        ]
    ++
      lib.concatMap (path: missing "user CA" (authorities.files (trusting path)) [ plantedFiles.trusted ])
        [
          plantedFiles.trusted
          "/etc/ssh-authority"
        ];

  labHost = with' baseHost {
    imports = [
      ./tap.nix
      {
        options.homelab = lib.optionalAttrs (!(base.options.homelab ? brokerTarget)) {
          brokerTarget.caPublicKey = unset;
        };
      }
    ];
    homelab.brokerTarget.caPublicKey = lib.mkForce plantedFiles.authority;
    users.users.root.openssh.authorizedKeys.keyFiles = [ plantedFiles.user ];
    programs.ssh.knownHosts.planted-file = {
      hostNames = [ "planted-file" ];
      publicKeyFile = plantedFiles.known;
    };
    services.openssh.settings.TrustedUserCAKeys = "/etc/planted/authority";
    environment.etc."planted/authority".source = plantedFiles.trusted;
    security.pki.certificateFiles = [ plantedFiles.certificate ];
    environment.etc."ssh/planted".source = plantedFiles.ssh;
    environment.etc."planted/root.crt".source = plantedFiles.root;
    users.users.root.openssh.authorizedKeys.keys = [ labPublic ];
    programs.ssh.knownHosts.planted = {
      hostNames = [ "planted" ];
      publicKey = identities.ssh.release.public;
    };
    security.pki.certificates = [ identities.certificates.root.pem ];
    services.openssh.extraConfig = "# ${identities.ssh.client.fingerprint}";
    nix.settings.trusted-public-keys = [ identities.cache_key ];
    environment.etc."planted.json".text = identities.passkeys.phone.credential_id;
    environment.etc."planted-publisher.json".text = identities.publishers.manifest.public_key;
  };
  labMaterial = isolation.material labHost;
in
{
  inherit labMaterial;
  keyFiles = lib.attrValues plantedFiles;

  parity =
    missing "difference" differences (
      map (p: "${p} (") [
        "firewall.allowedTCPPorts"
        "firewall.interfaces.enp6s0.allowedTCPPorts"
        "firewall.extraCommands"
        "firewall.extraInputRules"
        "firewall.nftables.enable"
        "firewall.nftables.tables.planted"
        "audit.rules"
        "access.sudo.rules"
        "caddy.planted"
        "access.sshd.settings.PermitRootLogin"
        "access.users.root.keyFiles"
        "systemd.sockets.planted"
        "systemd.serviceConfig.caddy.PlantedSetting"
      ]
    )
    ++ spurious "another broker configuration" (parity.compare otherConfig)
    ++ lib.optional (
      configPaths != [
        {
          lab = brokerJson;
          production = failClosed.configOf brokerHost;
        }
      ]
    ) "the two broker configurations aren't handed to the build"
    ++ missing "broker program" (parity.compare (brokerCompared (exec: "/planted${exec}"))) [
      "systemd.serviceConfig.broker.ExecStart (both) differs"
    ]
    ++ missing "unreadable command" (parity.compare (brokerCompared (_: "/planted/minz-broker"))) [
      "brokerConfig.passkeys (both) is on the list of allowed differences"
      "systemd.serviceConfig.broker.ExecStart (both) differs"
    ]
    ++ missing "entry without a configuration" (compare [ configEntry ] { }) [
      "brokerConfig.passkeys (both) is on the list of allowed differences"
    ]
    ++ missing "stale entry" stale [ "timesyncd (both) is on the list of allowed differences" ];

  failClosed =
    pkiCases
    ++ missing "value" (judge "minz-pki-0" openPki 7) pkiAlways
    ++ spurious "a closed broker" (judge failClosed.brokerHost good 1)
    ++ configCases
    ++ ruleCases
    ++ identityCases
    ++ missing "key file" (judge baseHost runtimeFile 1) runtimeMessages
    ++ missing "key file in phase 4" (judge baseHost runtimeFile 4) runtimeMessages
    ++ missing "broker" (broker mutedBroker 1) [
      "broker-egress is off"
      "broker-egress isn't an inet table"
      "broker.service doesn't name exactly one configuration"
    ]
    ++ missing "listener" (broker apiBroker 2) apiMessages
    ++ spurious "phase 3" (
      lib.filter (m: lib.any (w: lib.hasInfix w m) apiMessages) (broker apiBroker 3)
    )
    ++ missing "broker api" (judge failClosed.brokerHost openBrokerApi 2) openBrokerApiMessages
    ++ spurious "broker api phase 3" (
      lib.filter (m: lib.any (w: lib.hasInfix w m) openBrokerApiMessages) (
        judge failClosed.brokerHost openBrokerApi 3
      )
    )
    ++ missing "api auth alert" (judge "minz-obs-0" openObsApiAlert 2) [ obsApiAlertMessage ]
    ++ spurious "api auth alert phase 3" (
      lib.filter (lib.hasInfix obsApiAlertMessage) (judge "minz-obs-0" openObsApiAlert 3)
    )
    ++ missing "egress" wideEgress [
      "broker-egress allows 10.10.0.8 . tcp . 9443"
      "broker-egress lacks 10.10.0.6 . tcp . 443"
      "broker-egress has a rule this check doesn't know: accept"
      "broker-egress doesn't end in a reject"
    ]
    ++ missing "egress" (onlyBroker (judge failClosed.brokerHost base 1)) [
      "there is no broker-egress table"
    ]
    ++ lib.optionals hasEndpoints (
      missing "endpoint" (judge "minz-desktop" desktop 2) [ desktopMessage ]
      ++ missing "allowBrokerApi" (judge "minz-desktop" desktopApi 2) desktopApiMessages
      ++ spurious "allowBrokerApi phase 3" (
        lib.filter (m: lib.any (w: lib.hasInfix w m) desktopApiMessages) (judge "minz-desktop" desktopApi 3)
      )
    )
    ++ spurious "closed files" (failClosed.fileViolations closedFiles)
    ++ missing "file" (failClosed.fileViolations (closedFiles // openFiles)) [
      "common/broker-passkeys.nix isn't empty before phase 2"
      "the agent CA is committed before phase 3"
      "BROKER_READABLE isn't empty before phase 7"
      ".sops.yaml has the RPC key before phase 7"
    ]
    ++ spurious "phase 7" (failClosed.fileViolations (closedFiles // openFiles // { rollout = 7; }));

  isolation =
    missing "lab module" (isolation.violations { ${baseHost} = labHost; }) [
      "declares lab options"
      "has the lab's counter unit"
    ]
    ++ missing "key file" (isolation.authorityFiles { ${baseHost} = labHost; }) (
      lib.attrValues plantedFiles
    )
    ++ missing "key file" (isolation.violations { ${baseHost} = runtimeFile; }) runtimeMessages
    ++ trustCases
    ++ targetCases
    ++ settingsCases
    ++
      missing "identity"
        [ labMaterial ]
        [
          (lib.last (lib.splitString " " labPublic))
          (lib.last (lib.splitString " " identities.ssh.release.public))
          identities.ssh.client.fingerprint
          (lib.last (lib.splitString ":" identities.cache_key))
          identities.passkeys.phone.credential_id
          identities.publishers.manifest.public_key
          (lib.elemAt (lib.splitString "\n" identities.certificates.root.pem) 1)
        ];
}
