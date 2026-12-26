{ configOf, lib }:
let
  plain = v: builtins.fromJSON (builtins.unsafeDiscardStringContext (builtins.toJSON v));

  unitPrefixes = [
    "broker"
    "closure-publisher"
    "deploy-txn"
  ];
  followed =
    name:
    lib.elem name [
      "caddy"
      "step-ca"
    ]
    || lib.any (p: lib.hasPrefix p name) unitPrefixes;

  accessOf = c: {
    sshd = {
      inherit (c.services.openssh)
        authorizedKeysCommand
        authorizedKeysFiles
        enable
        extraConfig
        listenAddresses
        openFirewall
        ports
        settings
        ;
    };
    sudo = {
      inherit (c.security.sudo) enable extraConfig wheelNeedsPassword;
      rules = map (r: { inherit (r) commands groups users; }) c.security.sudo.extraRules;
    };
    users = lib.mapAttrs (_: u: {
      inherit (u)
        extraGroups
        group
        isNormalUser
        uid
        ;
      inherit (u.openssh.authorizedKeys) keyFiles keys;
    }) c.users.users;
    groups = lib.mapAttrs (_: g: { inherit (g) gid members; }) c.users.groups;
    trustedNixUsers = c.nix.settings.trusted-users;
  };

  narrow =
    c:
    plain {
      access = accessOf c;
      brokerTarget = c.homelab.brokerTarget;
    };

  probe =
    c:
    let
      configPath = configOf { config = c; };
      settled =
        name: serviceConfig:
        if name != "broker" || configPath == null then
          serviceConfig
        else
          serviceConfig
          // {
            ExecStart = map (builtins.replaceStrings [ configPath ] [ "broker-config.json" ]) (
              lib.toList serviceConfig.ExecStart
            );
          };
    in
    plain {
      firewall = {
        inherit (c.networking.firewall)
          allowedTCPPortRanges
          allowedTCPPorts
          allowedUDPPortRanges
          allowedUDPPorts
          backend
          checkReversePath
          enable
          extraCommands
          extraForwardRules
          extraInputRules
          extraStopCommands
          filterForward
          interfaces
          trustedInterfaces
          ;
        nftables = {
          inherit (c.networking.nftables) enable flushRuleset ruleset;
          tables = lib.mapAttrs (_: t: { inherit (t) content enable family; }) c.networking.nftables.tables;
        };
      };
      caddy = c.services.caddy.settings;
      access = accessOf c;
      audit = {
        inherit (c.security.audit) enable rules;
      };
      systemd = {
        sockets = lib.mapAttrs (_: s: {
          inherit (s)
            enable
            listenDatagrams
            listenStreams
            socketConfig
            ;
        }) c.systemd.sockets;
        services = lib.mapAttrs (_: s: s.enable) c.systemd.services;
        timers = lib.mapAttrs (_: t: t.enable) c.systemd.timers;
        timerConfig = lib.mapAttrs (_: t: t.timerConfig) (
          lib.filterAttrs (name: _: followed name) c.systemd.timers
        );
        serviceConfig = lib.mapAttrs (name: s: settled name s.serviceConfig) (
          lib.filterAttrs (name: _: followed name) c.systemd.services
        );
        networks = lib.mapAttrs (_: n: {
          inherit (n) address gateway matchConfig;
        }) c.systemd.network.networks;
      };
      deployTxn = lib.mapAttrs (_: e: e.text) (
        lib.filterAttrs (name: _: lib.hasPrefix "deploy-txn/" name) c.environment.etc
      );
      deployLock = c.system.preSwitchChecks.deployTxn or null;
      fsyncStorePaths = c.nix.settings.fsync-store-paths or false;
      timesyncd = c.services.timesyncd.enable;
      stepCa = lib.optionalAttrs c.services.step-ca.enable c.services.step-ca.settings;
      grafana = lib.optionalAttrs c.services.grafana.enable {
        inherit (c.services.grafana.provision) alerting datasources;
        plugins =
          if c.services.grafana.declarativePlugins == null then
            "undeclared"
          else
            map (p: p.pname) c.services.grafana.declarativePlugins;
      };
    };

  only = side: path: {
    inherit path side;
    text = "only in ${side}";
  };

  diff =
    path: production: lab:
    if production == lab then
      [ ]
    else if lib.isAttrs production && lib.isAttrs lab then
      lib.concatMap (
        k:
        let
          here = path ++ [ k ];
        in
        if !(lab ? ${k}) then
          [ (only "production" here) ]
        else if !(production ? ${k}) then
          [ (only "lab" here) ]
        else
          diff here production.${k} lab.${k}
      ) (lib.attrNames (production // lab))
    else
      [
        {
          inherit path;
          side = "both";
          text = "${builtins.toJSON production} in production, ${builtins.toJSON lab} in the lab";
        }
      ];

  show = d: "${lib.concatStringsSep "." d.path} (${d.side})";
  same = a: d: a.path == d.path && a.side == d.side;

  paths = c: {
    production = configOf { config = c.production; };
    lab = configOf { config = c.lab; };
  };
  readable = c: !lib.elem null (lib.attrValues (paths c));
  ofConfig = a: lib.head a.path == "brokerConfig";
in
{
  inherit probe;

  comparePartly =
    {
      name,
      production,
      lab,
    }:
    let
      workloadAccount =
        d:
        d.side == "production"
        && lib.elem (lib.take 2 d.path) [
          [
            "access"
            "users"
          ]
          [
            "access"
            "groups"
          ]
        ];
      found = lib.filter (d: !workloadAccount d) (diff [ ] (narrow production) (narrow lab));
    in
    map (d: "${name}: ${show d} differs: ${d.text}") found;

  compare =
    {
      name,
      production,
      lab,
      allowed,
    }@compared:
    let
      settled = if readable compared then lib.filter (a: !ofConfig a) allowed else allowed;
      found = diff [ ] (probe production) (probe lab);
      unexpected = lib.filter (d: !lib.any (a: same a d) settled) found;
      stale = lib.filter (a: !lib.any (same a) found) settled;
    in
    map (d: "${name}: ${show d} differs: ${d.text}") unexpected
    ++ map (a: "${name}: ${show a} is on the list of allowed differences but doesn't differ") stale;

  configs =
    compared:
    lib.optional (readable compared) (
      paths compared
      // {
        inherit (compared) name;
        allowed = map (a: { inherit (a) path side; }) (lib.filter ofConfig compared.allowed);
      }
    );
}
