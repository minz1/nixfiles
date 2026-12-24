{
  lib,
  buildGo127Module,
  golangci-lint,
  minz-broker,
}:

let
  buildGoModule = buildGo127Module.override { inherit (minz-broker) go; };
in
buildGoModule (finalAttrs: {
  pname = "labctl";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./.golangci.yml
      ./cmd
      ./go.mod
      ./internal
    ];
  };

  vendorHash = null;

  env.CGO_ENABLED = 0;

  ldflags = [
    "-s"
    "-w"
  ];

  passthru.tests = {
    lint = finalAttrs.finalPackage.overrideAttrs (old: {
      pname = "labctl-lint";
      nativeBuildInputs = old.nativeBuildInputs ++ [ golangci-lint ];
      buildPhase = ''
        runHook preBuild
        export HOME=$TMPDIR
        golangci-lint config verify
        golangci-lint run ./...
        runHook postBuild
      '';
      doCheck = false;
      installPhase = "touch $out";
    });

    race = finalAttrs.finalPackage.overrideAttrs (old: {
      pname = "labctl-race";
      env = old.env // {
        CGO_ENABLED = 1;
      };
      buildPhase = ''
        runHook preBuild
        go test -race ./...
        runHook postBuild
      '';
      doCheck = false;
      installPhase = "touch $out";
    });
  };

  meta = {
    description = "Stand-ins and software passkeys for the minz-broker simulation lab";
    mainProgram = "labctl";
    platforms = lib.platforms.linux;
  };
})
