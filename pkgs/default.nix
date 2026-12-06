final: _prev: {
  adguard-exporter = final.callPackage ./adguard-exporter.nix { };
  unifi-os-server = final.callPackage ./unifi-os-server.nix { };
}
