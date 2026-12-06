final: prev: {
  adguard-exporter = final.callPackage ./adguard-exporter.nix { };
  unifi-os-server = final.callPackage ./unifi-os-server.nix { };
  lune = prev.lune.overrideAttrs (old: {
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [
      final.pkg-config
      final.cmake
    ];
    buildInputs = (old.buildInputs or [ ]) ++ [
      final.zstd
      final.aws-lc
    ];
  });
}
