{
  lib,
  buildGo127Module,
  fetchurl,
  go_1_27,
  golangci-lint,
}:

let
  go = go_1_27.overrideAttrs (
    finalAttrs: _: {
      version = "1.27.5";
      src = fetchurl {
        url = "https://go.dev/dl/go${finalAttrs.version}.src.tar.gz";
        hash = "sha256-cri6xmlmaxpycG8HA7q/iTbzFhg6/UzcR5rbKlmzR3k=";
      };
    }
  );
  buildGoModule = buildGo127Module.override { inherit go; };
in
buildGoModule (finalAttrs: {
  pname = "minz-broker";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./.golangci.yml
      ./AGENTS.md
      ./CLAUDE.md
      ./cmd
      ./default.nix
      ./go.mod
      ./go.sum
      ./internal
      ./inventory
    ];
  };

  vendorHash = "sha256-xtYvoC+1d3DL+ruJZWlJYQi2e5c1vTuUWGMvqbehmqc=";

  subPackages = [ "cmd/minz-broker" ];

  env.CGO_ENABLED = 0;

  ldflags = [
    "-s"
    "-w"
    "-X main.version=${finalAttrs.version}"
  ];

  preCheck = "unset subPackages";

  passthru.tests = {
    lint = finalAttrs.finalPackage.overrideAttrs (old: {
      pname = "minz-broker-lint";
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
      pname = "minz-broker-race";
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
    description = "Just-in-time escalation broker with passkey approval";
    mainProgram = "minz-broker";
    platforms = lib.platforms.linux;
  };
})
