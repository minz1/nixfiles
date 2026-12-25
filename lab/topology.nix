{ lib, topology }:
let
  ip = node: network: topology.nodes.${node}.networks.${network}.ip;
  prefix = network: lib.toInt (lib.last (lib.splitString "/" topology.networks.${network}.subnet));
  edgePublic = lib.head (lib.splitString ":" topology.nodes.minz-vultr-nix-1.networks.edge.endpoint);
  on = network: address: "${address}/${toString (prefix network)}";
in
rec {
  hosts = {
    attic = ip "minz-attic-0" "incus_bridge";
    broker = ip "minz-broker-0" "incus_bridge";
    obs = ip "minz-obs-0" "incus_bridge";
    pki = ip "minz-pki-0" "incus_bridge";
    runner = ip "minz-runner-0" "incus_bridge";
    unifi = ip "minz-unifi-0" "incus_bridge";
  };

  vlans = {
    incus_bridge = 1;
    mgmt = 2;
    edge = 3;
    home_lan = 4;
  };

  interfaces = {
    incus_bridge = "enp5s0";
    home_lan = "enp6s0";
    mgmt = "lab-mgmt";
    edge = "lab-edge";
  };

  subnets = lib.mapAttrs (network: _: topology.networks.${network}.subnet) vlans;

  addresses = {
    inherit edgePublic;
    gateway = ip "minz-home-nix-0" "incus_bridge";
    gatewayMgmt = ip "minz-home-nix-0" "mgmt";
    gatewayEdge = ip "minz-home-nix-0" "edge";
    desktop = ip "minz-desktop" "mgmt";
    laptop = ip "minz-laptop" "mgmt";
    phone = ip "minz-iphone" "mgmt";
    hub = ip "minz-vultr-nix-0" "mgmt";
    edgeMgmt = ip "minz-vultr-nix-1" "mgmt";
    edgeTunnel = ip "minz-vultr-nix-1" "edge";
    identity = ip topology.services.authentik-oidc.host "incus_bridge";
    services = ip topology.services.services-caddy.host "incus_bridge";
    broker = topology.nodes.minz-broker-0.networks.incus_bridge.ip or "10.10.0.16";
  };

  attachments = {
    gateway = {
      incus_bridge = [ (on "incus_bridge" addresses.gateway) ];
      mgmt = [ (on "mgmt" addresses.gatewayMgmt) ];
      edge = [ (on "edge" addresses.gatewayEdge) ];
    };
    clients = {
      mgmt = map (on "mgmt") [
        addresses.desktop
        addresses.laptop
        addresses.phone
        addresses.hub
        addresses.edgeMgmt
      ];
      edge = [
        (on "edge" addresses.edgeTunnel)
        "${edgePublic}/32"
      ];
    };
    direct.incus_bridge = [
      (on "incus_bridge" addresses.gateway)
    ]
    ++ map (address: "${address}/32") [
      addresses.desktop
      addresses.laptop
      addresses.phone
    ];
    services.incus_bridge = map (on "incus_bridge") [
      addresses.identity
      addresses.services
    ];
  };

  hostTable =
    lib.concatStrings (
      lib.mapAttrsToList (
        name: node:
        lib.optionalString (node.kind != "device")
          "${(node.networks.incus_bridge or node.networks.mgmt).ip}  ${name}.internal\n"
      ) topology.nodes
    )
    + "${addresses.identity}  ${topology.contracts.publicHosts.auth}\n"
    + "${addresses.broker}  broker.minz1.com\n"
    + "${edgePublic}  git.minz1.com\n";
}
