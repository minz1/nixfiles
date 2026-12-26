{ authorities, lib }:
let
  plain = v: builtins.unsafeDiscardStringContext (builtins.toJSON v);
in
{
  authorityFiles = authorities.files;

  violations =
    hosts:
    lib.concatLists (
      lib.mapAttrsToList (
        name: host:
        lib.optional (host.options ? lab) "${name}: declares lab options"
        ++ lib.optional (host.config.systemd.services ? lab-tap) "${name}: has the lab's counter unit"
      ) hosts
    )
    ++ authorities.hiddenTrust hosts
    ++ authorities.unreadable hosts;

  material =
    host:
    let
      c = host.config;
      homelab = c.homelab or { };
      target = homelab.brokerTarget or { };
    in
    plain {
      users = lib.mapAttrs (_: u: u.openssh.authorizedKeys.keys) c.users.users;
      ssh = {
        known = lib.mapAttrs (_: k: k.publicKey) c.programs.ssh.knownHosts;
        server = {
          inherit (c.services.openssh) extraConfig settings;
        };
      };
      authorities = c.security.pki.certificates;
      files = lib.mapAttrs (_: e: e.text) c.environment.etc;
      nix = {
        inherit (c.nix.settings) substituters trusted-public-keys;
      };
      stepCa = lib.optionalAttrs c.services.step-ca.enable c.services.step-ca.settings;
      caddy = lib.optionalAttrs c.services.caddy.enable c.services.caddy.settings;
      broker = {
        api = homelab.broker.api or null;
        secretRecipients = lib.concatMap (f: map (r: r.key) f.recipients) (
          homelab.broker.secrets.files or [ ]
        );
        jwk = homelab.brokerCa.jwk or null;
        fingerprint = homelab.brokerAlerts.caFingerprint or null;
        hostKeys = homelab.broker.hostKeys or { };
        signers = target.releaseSigners or [ ];
        publishers = target.publisherKeys or [ ];
        authority = "${toString (target.caPublicKey or "")}";
        publisher = {
          gitHostKey = homelab.closurePublisher.gitHostKey or null;
          upstreamPublicKey = homelab.closurePublisher.upstreamPublicKey or null;
        };
      };
    };
}
