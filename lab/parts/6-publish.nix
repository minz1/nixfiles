{
  fixtures,
  identities,
  labTest,
  labTopology,
  labctl,
  lib,
  pkgs,
  programs,
  roles,
}:
let
  inherit (labTopology) addresses hosts;
  target = "minz-unifi-0";
  release = "26.05.20260101.abcdef0";
  publisherUid = "904";
  publisherTable = 102;
  releaseSigners = builtins.toFile "release-signers" ''
    lab-release namespaces="git" ${identities.ssh.release.public}
  '';
in
labTest {
  name = "6-publish";
  phase = 6;
  globalTimeout = 1800;
  hosts = {
    minz-attic-0 = {
      lab.secretFiles.attic_jwt_secret = "${import ./attic-token-key.nix { inherit pkgs; }}";
      services.atticd.settings = {
        chunking = {
          nar-size-threshold = 0;
          min-size = 16384;
          avg-size = 65536;
          max-size = 262144;
        };
        compression = {
          type = "zstd";
          level = 1;
        };
      };
      virtualisation.cores = lib.mkForce 4;
      virtualisation.memorySize = 1536;
      virtualisation.emptyDiskImages = lib.mkForce [
        {
          size = 6144;
          driveConfig.driveExtraOpts.cache = "unsafe";
        }
      ];
      environment.systemPackages = [ pkgs.attic-client ];
    };
    minz-broker-0 = {
      virtualisation.memorySize = 768;
      environment.systemPackages = [ labctl ];
    };
    minz-pki-0.virtualisation.memorySize = 768;
    ${target} = {
      lab.bootable = true;
      virtualisation.memorySize = 1536;
      virtualisation.emptyDiskImages = lib.mkForce [ 4096 ];
      system.nixos.label = lib.mkOverride 40 release;
      services.alloy.package = pkgs.writeShellScriptBin "alloy" ''
        [ "$1" != run ] || exec ${pkgs.coreutils}/bin/sleep infinity
      '';
    };
  };
  others.stub =
    { nodes, ... }:
    {
      imports = [
        roles.everything
        roles.standIns
        ../../modules/nixos/closure-publisher.nix
        (import ./git-server.nix {
          inherit
            fixtures
            identities
            labTopology
            lib
            pkgs
            ;
        })
      ];
      nixpkgs.overlays = [ (_: _: { inherit (pkgs) closure-publisher; }) ];
      homelab.closurePublisher = {
        enable = true;
        gitHostKey = identities.ssh.git-host.public;
        signersFile = releaseSigners;
        signingKeyId = identities.publishers.manifest.id;
        upstreamCacheUrl = "http://127.0.0.1:5000";
        upstreamPublicKey = identities.cache_key;
      };
      services.harmonia.cache = {
        enable = true;
        signKeyPaths = [ "${fixtures}/cache.secret" ];
        settings.bind = "127.0.0.1:5000";
      };
      virtualisation = {
        cores = lib.mkForce 4;
        memorySize = lib.mkForce 2048;
        diskSize = 8192;
        additionalPaths = [ nodes.${target}.system.build.toplevel ];
      };
      security.pki.certificateFiles = [ "${fixtures}/root.crt" ];
      environment.etc."ssl/internal-ca.crt".text = lib.mkForce identities.certificates.root.pem;
      environment.systemPackages = [
        pkgs.attic-client
        programs.deploy-adopt
        programs.release
      ];
      programs.ssh.extraConfig = ''
        Host ${hosts.broker} ${hosts.unifi}
          BindAddress ${addresses.desktop}
          IdentityFile /root/keys/ssh-client
          IdentitiesOnly yes
          StrictHostKeyChecking accept-new
      '';
      systemd.network.networks."10-incus_bridge" = {
        routingPolicyRules = [
          {
            User = publisherUid;
            Table = publisherTable;
            Priority = publisherTable;
          }
        ];
        routes = [
          {
            Destination = "${hosts.broker}/32";
            PreferredSource = addresses.desktop;
            Scope = "link";
            Table = publisherTable;
          }
        ];
      };
    };
  testScript =
    { nodes, ... }:
    let
      machine = nodes.${target}.system.build;
      plain = builtins.unsafeDiscardStringContext;
      known = {
        inherit (addresses) desktop phone;
        inherit (hosts) broker unifi;
        fixtures = "${fixtures}";
        flake = "${./release-flake.nix}";
        publisher = identities.publishers.manifest.id;
        signers = "${releaseSigners}";
        sqlite = lib.getExe pkgs.sqlite;
        system = {
          host = target;
          name = "nixos-system-${target}-${release}";
          toplevel = plain "${machine.toplevel}";
          etc = plain "${machine.etc}";
          revision = "abcdef0" + lib.fixedWidthString 33 "0" "";
          checks = import ../../modules/lib/broker-required-checks.nix;
        };
      };
    in
    lib.concatStringsSep "\n\n" [
      (builtins.readFile ./common.py)
      (builtins.readFile ./sshca.py)
      "LAB: dict[str, Any] = json.loads(${builtins.toJSON (builtins.toJSON known)})"
      (builtins.readFile ./releases.py)
      (builtins.readFile ./6-publish.py)
    ];
}
