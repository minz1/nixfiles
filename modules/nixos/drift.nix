{
  config,
  lib,
  pkgs,
  topology,
  mkHardened,
  ...
}:

let
  cfg = config.homelab.drift;
  fw = config.networking.firewall;
  textfileDir = "/run/prometheus-node-exporter-textfile";
  keyDirs = [
    "ssh/authorized_keys.d"
    "opk"
  ]
  ++ lib.optionals (config.homelab.brokerTarget.enable or false) [
    "ssh/broker_ca"
    "ssh/broker_principals"
  ];
  keyFiles =
    lib.mapAttrs' (name: file: lib.nameValuePair "/etc/${name}" "${file.source}") (
      lib.filterAttrs (
        name: _: lib.any (dir: lib.hasPrefix "${dir}/" name) keyDirs
      ) config.environment.etc
    )
    // {
      "${config.users.users.minz1.home}/.ssh/authorized_keys" = "absent";
    };
  listen = protocol: address: port: {
    inherit protocol address port;
    uid = "*";
  };
  parseListen =
    spec:
    let
      parts = builtins.match "^(.*):([0-9]+)$" spec;
      host = builtins.elemAt parts 0;
    in
    {
      address = if host == "" then "*" else host;
      port = lib.toInt (builtins.elemAt parts 1);
    };
  caddyUdpListeners =
    let
      servers = config.services.caddy.settings.apps.http.servers or { };
      caddyUid = toString config.users.users.caddy.uid;
      specs = lib.concatMap (s: s.listen or [ ]) (lib.attrValues servers);
    in
    lib.optionals config.services.caddy.enable (
      map (p: "udp ${p.address} ${toString p.port} ${caddyUid}") (
        lib.filter (p: p.port != 80) (map parseListen specs)
      )
    );
  sshdListeners =
    if config.services.openssh.listenAddresses == [ ] then
      map (listen "tcp" "*") config.services.openssh.ports
    else
      lib.concatMap (
        l: map (listen "tcp" l.addr) (if l.port == null then config.services.openssh.ports else [ l.port ])
      ) config.services.openssh.listenAddresses;
  declared = sshdListeners ++ cfg.expectedListeners;
  derived =
    map (listen "tcp" "*") (
      [
        80
        topology.hostPorts.node-exporter
      ]
      ++ fw.allowedTCPPorts
      ++ map (s: s.port) (
        lib.filter (s: s.host == config.networking.hostName) (lib.attrValues topology.services)
      )
    )
    ++ map (listen "udp" "*") fw.allowedUDPPorts
    ++ map (listen "tcp" "%${topology.networks.mgmt.interface}") config.homelab.wireguard.fleetTCPPorts
    ++ lib.concatLists (
      lib.mapAttrsToList (
        name: i:
        map (listen "tcp" "%${name}") i.allowedTCPPorts ++ map (listen "udp" "%${name}") i.allowedUDPPorts
      ) fw.interfaces
    );
  isDeclared = l: lib.any (d: d.protocol == l.protocol && d.port == l.port) declared;
  listeners = declared ++ lib.filter (l: !isDeclared l) derived;
  ownedListeners =
    let
      inherit (config.ids) uids;
    in
    [
      "udp * * ${toString uids.systemd-network}"
      "tcp * 5355 ${toString uids.systemd-resolve}"
      "udp * 5353 ${toString uids.systemd-resolve}"
      "udp * 5355 ${toString uids.systemd-resolve}"
    ]
    ++ caddyUdpListeners;
  expectedListeners = pkgs.writeText "drift-expected-listeners" (
    lib.concatLines (
      lib.unique (
        map (l: "${l.protocol} ${l.address} ${toString l.port} ${l.uid}") listeners ++ ownedListeners
      )
    )
  );
  driftMetrics = pkgs.writeShellApplication {
    name = "drift-metrics";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.diffutils
      pkgs.findutils
      pkgs.gawk
      pkgs.iproute2
    ];
    runtimeEnv = {
      TEXTFILE_DIR = textfileDir;
      EXPECTED_LISTENERS = expectedListeners;
    }
    // lib.optionalAttrs config.boot.isContainer {
      KEY_FILES = pkgs.writeText "drift-key-files" (
        lib.concatStrings (lib.mapAttrsToList (path: source: "${path}\t${source}\n") keyFiles)
      );
      KEY_OWNER = "0";
      KEY_DIRS = toString (map (dir: "/etc/${dir}") keyDirs);
    };
    text = builtins.readFile ../../scripts/drift-metrics.sh;
  };
in
{
  options.homelab.drift.expectedListeners = lib.mkOption {
    type = lib.types.listOf (
      lib.types.submodule {
        options = {
          protocol = lib.mkOption {
            type = lib.types.enum [
              "tcp"
              "udp"
            ];
            default = "tcp";
          };
          address = lib.mkOption {
            type = lib.types.strMatching "\\*|%[^[:space:]/]+|[0-9a-f.:]+";
            default = "*";
            description = "Bind address the listener must use: an IP, %interface for any address on that interface, or * for any address.";
          };
          port = lib.mkOption { type = lib.types.port; };
          uid = lib.mkOption {
            type = lib.types.strMatching "\\*|[0-9]+";
            default = "*";
            description = "Numeric UID that must own the listener, or * for any owner.";
          };
        };
      }
    );
    default = [ ];
    description = "Non-loopback listeners this host has besides sshd, its open firewall ports and topology services. An entry replaces the entries derived from the firewall and topology for the same protocol and port.";
  };

  config = {
    assertions = [
      {
        assertion = !config.homelab.agentHeartbeat.enable;
        message = "homelab.drift needs the default textfile directory, which homelab.agentHeartbeat replaces";
      }
    ];

    systemd.services.drift-metrics = {
      description = "Export unexpected listeners and changed key files to the node exporter textfile collector";
      serviceConfig =
        mkHardened {
          privateUsers = false;
          capabilityBoundingSet = "CAP_DAC_READ_SEARCH";
          addressFamilies = [ "AF_NETLINK" ];
          extraSystemCallFilter = [ "open_by_handle_at" ];
        }
        // {
          Type = "oneshot";
          ExecStart = lib.getExe driftMetrics;
          ProtectHome = "read-only";
          ProtectSystem = "strict";
          ReadWritePaths = [ textfileDir ];
          TimeoutStartSec = "1min";
        };
    };
    systemd.timers.drift-metrics = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "5min";
      };
    };
  };
}
