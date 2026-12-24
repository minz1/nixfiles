{
  lib,
  topology,
  services,
  contracts ? { },
  hostDirs,
}:
let
  inherit (builtins)
    attrNames
    attrValues
    concatMap
    filter
    head
    length
    ;
  inherit (lib) mapAttrsToList unique;

  cfg =
    (lib.evalModules {
      modules = [
        (import ./schema.nix { inherit lib hostDirs; })
        { inherit (topology) networks nodes; }
        services
        contracts
      ];
    }).config;

  nodeList = attrValues cfg.nodes;
  inherit (cfg.contracts) pki;
  internalFqdns = map (h: lib.toLower h.fqdn) (attrValues cfg.contracts.internalHosts);
  localPorts = concatMap (
    h:
    mapAttrsToList (n: v: {
      host = h;
      name = n;
      inherit (v) port;
    }) cfg.contracts.localPorts.${h}
  ) (attrNames cfg.contracts.localPorts);
  memberships = concatMap (
    n:
    mapAttrsToList (net: m: {
      node = n.name;
      inherit net;
      inherit (m)
        ip
        role
        endpoint
        extraAllowedIPs
        ;
    }) n.networks
  ) nodeList;
  inNet = net: filter (m: m.net == net) memberships;
  dupes = xs: unique (filter (x: length (filter (y: y == x) xs) > 1) xs);
  # shortcut: /24 only, upgrade if a non-/24 network is added
  prefixOf = subnet: lib.concatStringsSep "." (lib.take 3 (lib.splitString "." subnet));
  isRestricted = n: n.kind == "device" && !lib.elem "admin-client" n.roles;
  isGuest = node: node.kind == "incus-vm" || node.kind == "incus-container";
  guests = filter (n: isGuest n && n.incus != null && n.incus.running) nodeList;
  incusHost = lib.findFirst (n: n.kind == "incus-host") null nodeList;
  needs =
    n: field: value:
    lib.optional (value == null) "${n.name}: ${n.kind} needs ${field}";

  failures =
    mapAttrsToList (
      net: v:
      lib.optionalString (!lib.hasSuffix "/24" v.subnet) "network ${net}: subnet ${v.subnet} is not /24"
    ) cfg.networks
    ++ map (
      m:
      if !(cfg.networks ? ${m.net}) then
        "${m.node}: unknown network ${m.net}"
      else
        lib.optionalString (
          !lib.hasPrefix "${prefixOf cfg.networks.${m.net}.subnet}." m.ip
        ) "${m.node}: ${m.ip} is outside ${m.net} ${cfg.networks.${m.net}.subnet}"
    ) memberships
    ++ concatMap (net: map (ip: "${net}: duplicate IP ${ip}") (dupes (map (m: m.ip) (inNet net)))) (
      attrNames cfg.networks
    )
    ++ concatMap (
      net:
      let
        servers = filter (m: m.role == "server") (inNet net);
      in
      lib.optional (
        cfg.networks.${net}.type == "wireguard" && length servers != 1
      ) "${net}: needs exactly one server, has ${toString (length servers)}"
    ) (attrNames cfg.networks)
    ++ map (m: "${m.node}: endpoint on ${m.net} but role is not server") (
      filter (m: m.endpoint != null && m.role != "server") memberships
    )
    ++ concatMap (
      net:
      let
        v = cfg.networks.${net};
        hasExtra = lib.any (m: m.extraAllowedIPs != [ ]) (inNet net);
      in
      lib.optional (
        v.type == "wireguard" && v.isolated && hasExtra && v.routeTable == null
      ) "network ${net}: isolated wireguard network with extraAllowedIPs needs routeTable"
    ) (attrNames cfg.networks)
    ++ map (t: "duplicate network routeTable ${toString t}") (
      dupes (filter (t: t != null) (map (v: v.routeTable) (attrValues cfg.networks)))
    )
    ++ concatMap (
      n:
      if n.kind == "vps" then
        needs n "storage" n.storage
      else if n.kind == "incus-host" then
        needs n "storage" n.storage ++ needs n "memory" n.memory
      else if n.kind == "incus-vm" || n.kind == "incus-container" then
        needs n "incus" n.incus
        ++ lib.optionals (n.incus != null) (
          if n.kind == "incus-vm" then
            needs n "incus.nix_gib" n.incus.nix_gib
            ++ needs n "incus.total_gib" n.incus.total_gib
            ++
              lib.optional
                (n.incus.nix_gib != null && n.incus.total_gib != null && n.incus.nix_gib + 4 > n.incus.total_gib)
                "${n.name}: nix_gib ${toString n.incus.nix_gib} leaves under 4 GiB of total_gib ${toString n.incus.total_gib} for /persist"
            ++
              lib.optional (n.incus.swap_gib != null && (n.incus.swap_gib < 1 || n.incus.swap_gib > 9))
                "${n.name}: swap_gib ${toString n.incus.swap_gib} must be between 1 and 9 GiB to fit alongside ESP on the 10 GiB root disk"
          else
            needs n "incus.root_gib" n.incus.root_gib
            ++ lib.optional (n.incus.swap_gib != null) "${n.name}: swap_gib is only valid on incus-vm"
            ++ lib.optional (!n.incus.running) "${n.name}: running = false is only supported on incus-vm"
        )
      else
        [ ]
    ) nodeList
    ++ map (d: "hosts/${d} has no node in common/topology.nix") (
      filter (d: !(cfg.nodes ? ${d})) hostDirs
    )
    ++ mapAttrsToList (
      s: v:
      lib.optionalString (cfg.nodes.${v.host}.kind == "device") "service ${s}: host ${v.host} is a device"
    ) cfg.services
    ++ map (fqdn: "contracts: ${fqdn} is in both publicHosts and internalHosts") (
      lib.intersectLists (map lib.toLower (attrValues cfg.contracts.publicHosts)) internalFqdns
    )
    ++ mapAttrsToList (
      name: v:
      lib.optionalString (
        cfg.nodes.${v.host}.kind == "device"
      ) "contracts.internalHosts.${name}: host ${v.host} is a device"
    ) cfg.contracts.internalHosts
    ++ map (fqdn: "contracts.internalHosts: duplicate ${fqdn}") (dupes internalFqdns)
    ++ map (h: "contracts.localPorts: ${h} is not a node") (
      filter (h: !(cfg.nodes ? ${h})) (attrNames cfg.contracts.localPorts)
    )
    ++ map (hp: "two services or localPorts use ${hp}") (
      dupes (
        mapAttrsToList (_: v: "${v.host}:${toString v.port}") cfg.services
        ++ map (l: "${l.host}:${toString l.port}") localPorts
      )
    )
    ++ concatMap (
      l:
      mapAttrsToList (
        h: p:
        lib.optionalString (
          l.port == p
        ) "localPorts ${l.host}.${l.name} uses hostPort ${h}'s port ${toString p}"
      ) cfg.hostPorts
    ) localPorts
    ++ concatMap (
      s:
      mapAttrsToList (
        h: p:
        lib.optionalString (
          cfg.services.${s}.port == p
        ) "service ${s} uses hostPort ${h}'s port ${toString p}"
      ) cfg.hostPorts
    ) (attrNames cfg.services)
    ++ map (pci: "multiple running guests claim GPU ${pci}") (
      dupes (filter (g: g != null) (map (n: n.incus.gpu) guests))
    )
    ++ lib.optional (
      pki.certLifetimeHours <= 0
    ) "contracts.pki: certLifetimeHours ${toString pki.certLifetimeHours} must be positive"
    ++ lib.optional (
      pki.validMinDays <= 0
    ) "contracts.pki: validMinDays ${toString pki.validMinDays} must be positive"
    ++
      lib.optional (pki.validMinDays * 24 >= pki.certLifetimeHours)
        "contracts.pki: validMinDays ${toString pki.validMinDays} is not shorter than certLifetimeHours ${toString pki.certLifetimeHours}, so every check would renew"
    ++ lib.optional (
      filter (n: lib.elem "admin-client" n.roles) nodeList == [ ]
    ) "no node has role admin-client"
    ++ map (n: "${n.name}: allowedServices is only for a device without role admin-client") (
      filter (n: n.allowedServices != [ ] && !isRestricted n) nodeList
    )
    ++ map (n: "${n.name}: allowedEndpoints is only for a device without role admin-client") (
      filter (n: n.allowedEndpoints != [ ] && !isRestricted n) nodeList
    )
    # shortcut: every guest counts against the one incus host, upgrade if a second incus host is added
    ++ lib.optionals (incusHost != null && incusHost.memory != null) (
      let
        mem = incusHost.memory;
        sum = lib.foldl' (acc: n: acc + n.incus.memory_gib) 0 guests;
        cap = (mem.total_gib - mem.reserve_gib) * mem.overcommit;
      in
      lib.optional (sum > cap)
        "guest memory ${toString sum} GiB exceeds ${incusHost.name}'s overcommit cap ${builtins.toJSON cap} GiB"
      ++ map (
        n:
        "${n.name}: memory_gib ${toString n.incus.memory_gib} exceeds ${incusHost.name}'s ${toString mem.total_gib} GiB minus ${toString mem.reserve_gib} GiB reserve"
      ) (filter (n: n.incus.memory_gib > mem.total_gib - mem.reserve_gib) guests)
    );

  errors = filter (e: e != "") failures;
  undeployed = map (n: n.name) (filter (n: n.kind != "device" && !n.hasConfig) nodeList);
  checked =
    if errors != [ ] then
      throw "fleet: invalid topology:\n  ${lib.concatStringsSep "\n  " errors}"
    else
      lib.warnIf (
        undeployed != [ ]
      ) "nixfiles: skipping undeployed VMs: ${lib.concatStringsSep ", " undeployed}" true;
  guard = x: builtins.seq checked x;

  nodes = guard cfg.nodes;

  addressOf =
    from: to:
    let
      fromNets = if nodes ? ${from} then nodes.${from}.networks else { };
      toNets = nodes.${to}.networks;
      shared = filter (net: fromNets ? ${net} && toNets ? ${net}) [
        "incus_bridge"
        "mgmt"
        "edge"
      ];
      own = filter (net: toNets ? ${net}) [
        "mgmt"
        "incus_bridge"
      ];
    in
    if shared != [ ] then
      toNets.${head shared}.ip
    else if own != [ ] then
      toNets.${head own}.ip
    else
      null;

  services' = guard cfg.services;
in
{
  inherit nodes addressOf;
  inherit isGuest;
  networks = guard cfg.networks;
  services = services';
  hostPorts = guard cfg.hostPorts;
  contracts = guard cfg.contracts;
  withRole = role: map (n: n.name) (filter (n: lib.elem role n.roles) nodeList);
  fleetSourcesFor =
    host:
    filter (ip: ip != null) (
      map (n: addressOf host n.name) (filter (n: n.name != host && !isRestricted n) nodeList)
    );
  restrictedDevices = map (n: {
    inherit (n.networks.mgmt) ip;
    endpoints =
      map (s: {
        ip = addressOf n.name services'.${s}.host;
        inherit (services'.${s}) port;
      }) n.allowedServices
      ++ map (e: {
        ip = addressOf n.name e.host;
        inherit (e) port;
      }) n.allowedEndpoints;
  }) (filter (n: isRestricted n && n.networks ? mgmt) nodeList);
  tunnelEndpoints = lib.sort lib.lessThan (
    map (m: m.ip) (
      filter (
        m:
        nodes.${m.node}.kind == "vps"
        && cfg.networks.${m.net}.type == "wireguard"
        && !cfg.networks.${m.net}.isolated
      ) memberships
    )
  );
  endpointsFor =
    host:
    lib.mapAttrs (_: s: {
      ip = addressOf host s.host;
      inherit (s) port;
    }) services';
}
