{
  authorities,
  lib,
  pkgs,
  topology,
}:
let
  brokerHost = "minz-broker-0";
  brokerIp = topology.nodes.${brokerHost}.networks.incus_bridge.ip or "10.10.0.16";
  pkiHost = "minz-pki-0";
  roots = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";

  oldSshCa = [
    "SHA256:5qMjqUY1MHSkgOX4B+/7eTFpna4uOISD45iYSdvIQhQ"
    "AAAAC3NzaC1lZDI1NTE5AAAAIOSPOtd/KOW8imCs/+f7S9po/pu+xhVebuW0Vtg4207l"
  ];

  upstreamCache = {
    url = "https://cache.nixos.org";
    key = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=";
  };

  plain = v: builtins.unsafeDiscardStringContext (builtins.toJSON v);
  mentions =
    needle: v:
    let
      text = plain v;
    in
    builtins.replaceStrings [ needle ] [ "" ] text != text;
  when = condition: message: lib.optional condition message;
  words = text: lib.filter (w: lib.isString w && w != "") (builtins.split "[^0-9.]+" text);

  portSettings =
    c:
    let
      fw = c.networking.firewall;
      numbers = s: map toString (s.allowedTCPPorts ++ s.allowedUDPPorts);
      ranges = s: s.allowedTCPPortRanges ++ s.allowedUDPPortRanges;
      scopes = [ fw ] ++ lib.attrValues fw.interfaces;
      texts = [
        fw.extraInputRules
        fw.extraCommands
        c.networking.nftables.ruleset
      ]
      ++ lib.mapAttrsToList (_: t: t.content) c.networking.nftables.tables;
      streams = lib.concatMap (s: s.listenStreams ++ s.listenDatagrams) (
        lib.attrValues c.systemd.sockets
      );
      caddy = lib.concatMap (s: s.listen or [ ]) (
        lib.attrValues (c.services.caddy.settings.apps.http.servers or { })
      );
      portOf = address: lib.last (lib.splitString ":" address);
    in
    {
      opened = lib.concatMap numbers scopes ++ lib.concatMap words texts;
      ranges = lib.concatMap ranges scopes;
      listening = map portOf (streams ++ caddy);
    };

  usesPort =
    c: port:
    let
      s = portSettings c;
      number = toString port;
    in
    lib.elem number (s.opened ++ s.listening) || lib.any (r: r.from <= port && port <= r.to) s.ranges;

  gitAddress = lib.head (lib.splitString ":" topology.nodes.minz-vultr-nix-1.networks.edge.endpoint);

  egressPairs =
    rollout: releases: secrets:
    let
      at = address: port: "${address} . tcp . ${toString port}";
      node = name: network: topology.nodes.${name}.networks.${network}.ip;
      guest = name: node name "incus_bridge";
      gateway = node "minz-home-nix-0" "incus_bridge";
    in
    {
      required = [
        (at (guest topology.services.authentik-oidc.host) 443)
        (at (guest topology.services.services-caddy.host) 443)
      ]
      ++ lib.optionals (rollout >= 4) [
        (at (guest pkiHost) 9443)
        (at (guest pkiHost) 9444)
      ]
      ++ lib.optional (rollout >= 6 && releases || rollout >= 7 && secrets) (at gitAddress 22);
      optional = [
        "${gateway} . udp . 53"
        "${gateway} . tcp . 53"
      ]
      ++ lib.optionals (rollout >= 4) (
        map (name: at (guest name) 22) [
          "minz-game-0"
          "minz-git-0"
          "minz-media-0"
          "minz-obs-0"
          "minz-runner-0"
          "minz-services-0"
          "minz-unifi-0"
        ]
      )
      ++ lib.optionals (rollout >= 6) [
        (at (node "minz-vultr-nix-0" "mgmt") 22)
        (at (node "minz-vultr-nix-1" "mgmt") 22)
      ];
    };

  egress =
    rollout: c:
    let
      table = c.networking.nftables.tables.broker-egress or null;
      want = egressPairs rollout (c.homelab.broker.releases.enable or false) (
        (c.homelab.broker.secrets.files or [ ]) != [ ]
      );
      squeeze = line: lib.concatStringsSep " " (lib.filter (w: w != "") (lib.splitString " " line));
      lines = lib.filter (l: l != "") (map squeeze (lib.splitString "\n" (table.content or "")));
      uid = toString (c.users.users.broker.uid or "missing");
      harmless = [
        "table inet broker-egress {"
        "chain output {"
        "chain broker {"
        "}"
        "type filter hook output priority filter; policy accept;"
        "meta skuid ${uid} jump broker"
        "ct state established,related accept"
        "oifname \"lo\" accept"
        "oifname \"lo\" ip daddr . meta l4proto . th dport { 127.0.0.53 . udp . 53, 127.0.0.53 . tcp . 53 } accept"
        "counter reject with icmpx admin-prohibited"
      ];
      pairsOf =
        line:
        let
          both = builtins.match "ip daddr \\. meta l4proto \\. th dport [{] (.*) [}] accept" line;
          tcp = builtins.match "ip daddr \\. tcp dport [{] (.*) [}] accept" line;
          items = text: lib.splitString ", " (lib.head text);
          insert = item: lib.concatStringsSep " . tcp . " (lib.splitString " . " item);
        in
        if both != null then
          items both
        else if tcp != null then
          map insert (items tcp)
        else
          null;
      open = lib.filter (l: !lib.elem l harmless) lines;
      unread = lib.filter (l: pairsOf l == null) open;
      pairs = lib.concatMap (l: if pairsOf l == null then [ ] else pairsOf l) open;
      extra = lib.subtractLists (want.required ++ want.optional) pairs;
      absent = lib.subtractLists pairs want.required;
      hooked = [
        "chain output {"
        "type filter hook output priority filter; policy accept;"
        "meta skuid ${uid} jump broker"
        "}"
        "chain broker {"
      ];
      reject = "counter reject with icmpx admin-prohibited";
      body = lib.filter (l: l != "table inet broker-egress {") lines;
      service = c.systemd.services.broker.serviceConfig or { };
      egressUser =
        unit: sc:
        when ((sc.User or null) != "broker") "${unit} doesn't run as the user that broker-egress limits"
        ++ when ((sc.DynamicUser or false) != false) "${unit} has DynamicUser";
    in
    egressUser "broker.service" service
    ++ lib.optionals (c.systemd.services ? broker-secrets-fetch) (
      egressUser "broker-secrets-fetch.service" (
        c.systemd.services.broker-secrets-fetch.serviceConfig or { }
      )
    )
    ++ (
      if table == null || !c.networking.nftables.enable then
        [ "there is no broker-egress table" ]
      else
        when (!(table.enable or true)) "broker-egress is off"
        ++ when ((table.family or "") != "inet") "broker-egress isn't an inet table"
        ++ map (l: "broker-egress has a rule this check doesn't know: ${l}") unread
        ++ map (p: "broker-egress allows ${p}") extra
        ++ map (p: "broker-egress lacks ${p}") absent
        ++ map (l: "broker-egress lacks the line ${l}") (lib.subtractLists lines (hooked ++ [ reject ]))
        ++ when (
          lib.take (lib.length hooked) body != hooked
        ) "broker-egress doesn't start with a hooked output chain that jumps to the broker chain"
        ++ when (
          lib.last ([ "" ] ++ lib.filter (l: l != "}") lines) != reject
        ) "broker-egress doesn't end in a reject"
    );

  knownOptions = {
    broker = [
      "api"
      "apiListener"
      "hostKeys"
      "leases"
      "passkeyPolicy"
      "releases"
      "secrets"
      "sensitivePaths"
      "targets"
      "unitActions"
    ];
    brokerAlerts = [
      "apiAuthFailed"
      "brokeredHosts"
      "caFingerprint"
      "deployTxn"
    ];
    brokerCa = [
      "allowActivate"
      "allowOps"
      "brokeredHosts"
      "enable"
      "jwk"
    ];
    brokerEvidence = [ "enable" ];
    brokerTarget = [
      "caPublicKey"
      "confirmDeadline"
      "enable"
      "publisherKeys"
      "releaseSigners"
      "unitActions"
    ];
    closurePublisher = [
      "enable"
      "gitHostKey"
      "signersFile"
      "signingKeyId"
      "upstreamCacheUrl"
      "upstreamPublicKey"
    ];
  };

  unknownOptions =
    host:
    let
      declared = lib.filterAttrs (n: _: lib.hasPrefix "broker" n || lib.hasPrefix "closure" n) (
        host.options.homelab or { }
      );
    in
    lib.concatLists (
      lib.mapAttrsToList (
        area: inner:
        map (o: "homelab.${area}.${o} is new, teach lab/fail-closed.nix when it may open") (
          lib.subtractLists (knownOptions.${area} or [ ]) (lib.attrNames inner)
        )
      ) declared
    );

  always =
    name: host:
    let
      c = host.config;
      target = c.homelab.brokerTarget or { };
      publisher = c.homelab.closurePublisher or { };
      sshCaPlaces = [
        c.services.openssh.settings
        c.services.openssh.extraConfig
        (lib.mapAttrsToList (_: u: u.openssh.authorizedKeys.keys) c.users.users)
        (lib.mapAttrsToList (_: k: k.publicKey) c.programs.ssh.knownHosts)
        (lib.mapAttrsToList (_: e: e.text) c.environment.etc)
        (target.caPublicKey or null)
        (c.homelab.brokerAlerts.caFingerprint or null)
      ]
      ++ lib.optional c.services.step-ca.enable c.services.step-ca.settings
      ++ lib.optional c.services.grafana.enable c.services.grafana.provision.alerting;
    in
    map (k: "the old SSH user CA ${k} is in use") (lib.filter (k: mentions k sshCaPlaces) oldSshCa)
    ++ unknownOptions host
    ++ when ((target.confirmDeadline or 300) != 300) "homelab.brokerTarget.confirmDeadline isn't 300"
    ++ when (
      (publisher.upstreamCacheUrl or upstreamCache.url) != upstreamCache.url
    ) "homelab.closurePublisher.upstreamCacheUrl isn't ${upstreamCache.url}"
    ++ when (
      (publisher.upstreamPublicKey or upstreamCache.key) != upstreamCache.key
    ) "homelab.closurePublisher.upstreamPublicKey isn't that of cache.nixos.org"
    ++ when (
      (target.enable or false) && lib.elem "control-plane" (topology.nodes.${name}.roles or [ ])
    ) "a denied host has homelab.brokerTarget.enable";

  closed =
    rollout: name: host:
    let
      c = host.config;
      broker = c.homelab.broker or { };
      alerts = c.homelab.brokerAlerts or { };
      agentHost = c.homelab.agentHost or { };
      ca = c.homelab.brokerCa or { };
      evidence = c.homelab.brokerEvidence or { };
      target = c.homelab.brokerTarget or { };
      publisher = c.homelab.closurePublisher or { };
      before =
        phase: found:
        lib.optionals (rollout < phase) (map (m: "${m} before phase ${toString phase}") found);
      hasUnit =
        prefix:
        lib.any (lib.hasPrefix prefix) (
          lib.attrNames c.systemd.services
          ++ lib.attrNames c.systemd.sockets
          ++ lib.attrNames c.systemd.timers
        );
      hasUser = prefix: lib.any (lib.hasPrefix prefix) (lib.attrNames c.users.users);
      hasEtc = prefix: lib.any (lib.hasPrefix prefix) (lib.attrNames c.environment.etc);
      provisioners = c.services.step-ca.settings.authority.provisioners or [ ];
    in
    before 2 (when (broker.passkeyPolicy.enforce or false) "homelab.broker.passkeyPolicy.enforce is on")
    ++ before 3 (
      when (broker.apiListener or false) "homelab.broker.apiListener is on"
      ++ when ((broker.api.clientCaFile or null) != null) "homelab.broker.api.clientCaFile is set"
      ++ when ((broker.api.identities or [ ]) != [ ]) "homelab.broker.api.identities isn't empty"
      ++ when ((broker.api.publisherKeys or [ ]) != [ ]) "homelab.broker.api.publisherKeys isn't empty"
      ++ when (alerts.apiAuthFailed or false) "homelab.brokerAlerts.apiAuthFailed is on"
      ++ when (agentHost.allowBrokerApi or false) "homelab.agentHost.allowBrokerApi is on"
      ++ when (hasUnit "broker-api") "there is a broker-api unit"
      ++ when (name == brokerHost && usesPort c 8443) "port 8443 is open or served"
      ++ when (lib.any (e: e.address == brokerIp && e.port == 8443) (
        agentHost.allowedEndpoints or [ ]
      )) "homelab.agentHost.allowedEndpoints reaches ${brokerIp}:8443"
    )
    ++ before 4 (
      when ((broker.targets or [ ]) != [ ]) "homelab.broker.targets isn't empty"
      ++ when ((alerts.caFingerprint or null) != null) "homelab.brokerAlerts.caFingerprint is set"
      ++ when (ca.enable or false) "homelab.brokerCa.enable is on"
      ++ when (target.enable or false) "homelab.brokerTarget.enable is on"
      ++ when (evidence.enable or false) "homelab.brokerEvidence.enable is on"
      ++ when (hasUnit "broker-evidence") "there is a broker-evidence unit"
      ++ when (hasUser "broker-") "there is a broker-* user"
      ++ when (name == pkiHost && usesPort c 9444) "port 9444 is open or served"
      ++ when (lib.any (p: p.type != "ACME") provisioners) "step-ca has a provisioner other than ACME"
      ++ when (c.services.step-ca.enable && c.services.step-ca.settings ? ssh) "step-ca has an SSH CA"
      ++ when (mentions "TrustedUserCAKeys" [
        c.services.openssh.settings
        c.services.openssh.extraConfig
      ]) "sshd trusts a user CA"
    )
    ++ before 5 (
      when (ca.allowOps or false) "homelab.brokerCa.allowOps is on"
      ++ when ((broker.unitActions or [ ]) != [ ]) "homelab.broker.unitActions isn't empty"
      ++ when (broker.leases.enable or false) "homelab.broker.leases.enable is on"
      ++ when (
        !lib.elem (target.unitActions or [ ]) [
          [ ]
          { }
        ]
      ) "homelab.brokerTarget.unitActions isn't empty"
    )
    ++ before 6 (
      when (ca.allowActivate or false) "homelab.brokerCa.allowActivate is on"
      ++ when (broker.releases.enable or false) "homelab.broker.releases.enable is on"
      ++ when ((broker.sensitivePaths or [ ]) != [ ]) "homelab.broker.sensitivePaths isn't empty"
      ++ when (alerts.deployTxn or false) "homelab.brokerAlerts.deployTxn is on"
      ++ when ((target.releaseSigners or [ ]) != [ ]) "there are release signers"
      ++ when ((target.publisherKeys or [ ]) != [ ]) "there are publisher keys"
      ++ when (publisher.enable or false) "homelab.closurePublisher.enable is on"
      ++ when (hasUnit "closure-publisher") "there is a closure-publisher unit"
      ++ when (hasUser "closure-publisher") "there is a closure-publisher user"
      ++ when (hasUnit "deploy-txn") "there is a deploy-txn unit"
      ++ when (hasEtc "deploy-txn") "there is a deploy-txn configuration"
      ++ when (mentions "broker-deploy" (
        c.nix.settings.trusted-public-keys or [ ]
      )) "Nix trusts the broker's cache"
    )
    ++ before 7 (
      when ((broker.secrets.files or [ ]) != [ ]) "homelab.broker.secrets.files isn't empty"
      ++ when (hasUnit "broker-secrets") "there is a broker-secrets unit"
    )
    ++ lib.optionals (name == brokerHost) (
      egress rollout c
      ++ when (
        configOf host == null
      ) "broker.service doesn't name exactly one configuration in the Nix store with --config"
    );

  configOf =
    host:
    let
      exec = map toString (
        lib.toList (host.config.systemd.services.broker.serviceConfig.ExecStart or "")
      );
      active = lib.foldl' (kept: line: if line == "" then [ ] else kept ++ [ line ]) [ ] exec;
      line = lib.concatStringsSep "\n" active;
      words = lib.filter (w: lib.isString w && w != "") (builtins.split "[ \t]+|=" line);
      path = lib.addContextFrom line (lib.last ([ "" ] ++ words));
    in
    if
      lib.length active == 1
      && lib.length words == 3
      && lib.elem (lib.elemAt words 1) [
        "--config"
        "-config"
      ]
      && authorities.inStore path
    then
      path
    else
      null;
in
{
  inherit brokerHost configOf oldSshCa;

  violations =
    { rollout, hosts }:
    lib.concatLists (
      lib.mapAttrsToList (
        name: host: map (m: "${name}: ${m}") (always name host ++ closed rollout name host)
      ) hosts
    )
    ++ authorities.hiddenTrust hosts
    ++ authorities.unreadable hosts;

  fileViolations =
    {
      rollout,
      passkeys,
      sopsPolicy,
      sopsRules,
      agentCa,
      releaseSigners,
    }:
    lib.optionals (rollout < 2) (
      when (passkeys != [ ]) "common/broker-passkeys.nix isn't empty before phase 2"
    )
    ++ lib.optionals (rollout < 3) (when agentCa "the agent CA is committed before phase 3")
    ++ lib.optionals (rollout < 6) (
      when (releaseSigners != "") "common/release-signers isn't empty before phase 6"
    )
    ++ lib.optionals (rollout < 7) (
      when (
        !lib.hasInfix "\nBROKER_READABLE = ()\n" sopsPolicy
      ) "BROKER_READABLE isn't empty before phase 7"
      ++ when (lib.hasInfix "minz-broker-0-rpc" sopsRules) ".sops.yaml has the RPC key before phase 7"
    );

  check =
    {
      rollout,
      hosts,
      planted,
      source,
    }:
    let
      marks = pkgs.writeText "old-ssh-ca" (lib.concatLines oldSshCa);
      good = builtins.toJSON {
        state_dir = "/var/lib/broker";
        oidc = { };
        ntfy = { };
        passkeys = [ ];
        ui_tls = {
          roots_file = roots;
          issuer_organization = "Let's Encrypt";
        };
      };
    in
    pkgs.runCommand "broker-fail-closed"
      {
        nativeBuildInputs = [ pkgs.jq ];
        config = lib.optionalString (hosts ? ${brokerHost}) (toString (configOf hosts.${brokerHost}));
        inherit good planted roots;
        files = authorities.files hosts;
        __structuredAttrs = true;
      }
      ''
        ${authorities.collect}
        fail() {
          echo "broker-fail-closed: $*" >&2
          exit 1
        }
        judge() {
          jq -r --argjson rollout "$1" --arg roots "$roots" -f ${./broker-config.jq}
        }
        accepted() {
          [ -z "$(jq "$2" <<< "$good" | judge "$1")" ] || {
            echo "a good broker configuration was refused: phase $1, $2" >&2
            exit 1
          }
        }
        refused() {
          local said
          said=$(jq "$2" <<< "$good" | judge "$1")
          [ -n "$said" ] || {
            echo "a planted broker configuration went unnoticed: phase $1, $2" >&2
            exit 1
          }
        }
        accepted 1 .
        accepted 1 '.heartbeat_seconds = 300'
        accepted 2 '.passkeys = [{}]'
        accepted 2 '.passkeys = [{}] | .passkey_policy = {enforce: true}'
        accepted 3 '.api_listener = true | .passkeys = [{}]'
        refused 1 '.passkeys = [{}]'
        refused 1 '.passkey_policy = {enforce: true}'
        refused 1 'del(.passkeys)'
        refused 1 '.heartbeat_seconds = 5'
        refused 1 '.ui_tls.roots_file = "/etc/ssl/certs/ca-bundle.crt"'
        refused 1 '.ui_tls.issuer_organization = "Internal"'
        refused 2 '.api_listener = true'
        refused 2 '.api = {}'
        accepted 4 '.ssh_ca = {} | .evidence = {} | .targets = [{}]'
        refused 3 '.ssh_ca = {}'
        refused 3 '.evidence = {}'
        refused 3 '.targets = [{}]'
        accepted 5 '.unit_actions = [{}]'
        accepted 5 '.unit_actions = [{}] | .leases = {enable: true}'
        refused 1 '.unit_actions = [{}]'
        refused 4 '.unit_actions = [{}]'
        refused 4 '.leases = {enable: true}'
        accepted 5 '.sensitive_paths = []'
        accepted 6 '.releases = {} | .sensitive_paths = [{}]'
        accepted 7 '.secrets = {}'
        refused 7 '.dev_executors = {git: {enable: true}}'
        refused 3 '.secrets = {}'
        refused 6 '.secrets = {}'
        refused 1 '.releases = {}'
        refused 1 '.sensitive_paths = [{}]'
        refused 5 '.releases = {}'
        refused 5 '.sensitive_paths = [{}]'
        refused 3 '.api = {publisher_keys: [{}]} | .releases = {}'

        judge_file() {
          local problems
          [ -r "$1" ] || {
            echo "broker-fail-closed: can't read the broker's configuration '$1'" >&2
            return 1
          }
          jq -es 'length == 1 and (.[0] | type == "object")' "$1" > /dev/null || {
            echo "broker-fail-closed: '$1' isn't one JSON object" >&2
            return 1
          }
          problems=$(judge ${toString rollout} < "$1") || return 1
          [ -z "$problems" ] || {
            printf 'broker-fail-closed: %s\n' "$problems" >&2
            return 1
          }
        }
        jq 'if ${toString rollout} < 2 then . else .passkeys = [{}] end' <<< "$good" > good.json
        judge_file good.json || fail "a good configuration file was refused"
        : > empty.json
        echo '{' > broken.json
        for bad in "" missing.json empty.json broken.json; do
          if judge_file "$bad" 2> /dev/null; then
            fail "the unusable configuration file '$bad' was accepted"
          fi
        done
        ${lib.optionalString (hosts ? ${brokerHost}) ''judge_file "$config" || exit 1''}

        search() {
          local root=$1 found=1 files index rc
          (cd "$root" && find . \( -path ./docs -o -path ./lab/fail-closed.nix \) -prune -o -type f -print0) > list
          mapfile -d "" -t files < list
          [ "''${#files[@]}" -gt 0 ] || fail "$root has no files"
          for ((index = 0; index < ''${#files[@]}; index += 500)); do
            rc=0
            (cd "$root" && grep -aHnFf ${marks} -- "''${files[@]:index:500}") || rc=$?
            [ "$rc" -le 1 ] || fail "could not search every file in $root"
            [ "$rc" -eq 1 ] || found=0
          done
          return "$found"
        }
        if search ${source}; then
          fail "the old SSH user CA is back"
        fi
        collect authorities "''${files[@]}"
        if search authorities; then
          fail "a host uses a key file with the old SSH user CA"
        fi

        for place in ca.pub hosts/docs/ca.pub hosts/fail-closed.nix lab/other.nix; do
          rm -rf tree
          mkdir -p "tree/$(dirname "$place")"
          printf 'ssh-ed25519 %s\n' ${lib.escapeShellArg (lib.last oldSshCa)} > "tree/$place"
          search tree > /dev/null || fail "the old SSH user CA in $place went unnoticed"
        done
        printf '\0binary\0ssh-ed25519 %s\n' ${lib.escapeShellArg (lib.last oldSshCa)} > tree/lab/other.nix
        search tree > said || fail "the old SSH user CA in a binary file went unnoticed"
        grep -aq '^./lab/other.nix:[0-9]' said || fail "a match in a binary file isn't shown"
        [ "''${#planted[@]}" -gt 0 ] || fail "no key files are planted"
        for file in "''${planted[@]}"; do
          rm -rf one
          collect one "$file"
          search one > /dev/null || fail "the old SSH user CA in the key file $file went unnoticed"
        done
        touch "$out"
      '';
}
