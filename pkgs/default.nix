final: prev: {
  adguard-exporter = final.callPackage ./adguard-exporter.nix { };
  minz-broker = final.callPackage ./minz-broker { };
  unifi-os-server = final.callPackage ./unifi-os-server.nix { };
  forgejo =
    if prev.lib.versionAtLeast prev.forgejo.version "17.0.5" then
      prev.forgejo
    else
      final.callPackage (import "${prev.path}/pkgs/by-name/fo/forgejo/generic.nix" {
        version = "17.0.5";
        hash = "sha256-tl0CDBu7p/Ndjc7LrG38OTzF9ZZL/vLapU+MQNmC8o0=";
        npmDepsHash = "sha256-DpKuQ+jVijX0BdldFjkS+8nseJ5DXR4xw+PHGBwHKLQ=";
        vendorHash = "sha256-ijZs27g3zv1ND1dcxhEzAZSoZWcOP0OTI7lvqhRNrwA=";
      }) { };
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
