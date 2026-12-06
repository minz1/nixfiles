final: _prev: {
  adguard-exporter = final.callPackage ./adguard-exporter.nix { };
  mongodb-ce-8_0 = final.callPackage ./mongodb-ce-8_0.nix { };
}
