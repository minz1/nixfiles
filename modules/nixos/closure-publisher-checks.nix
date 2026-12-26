{
  assertionCheck,
  host,
  lib,
}:
let
  key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
  signers = builtins.toFile "check-release-signers";
  inherit (import ../lib/release-signers.nix { inherit lib; }) usable;
  unusable = [
    ""
    "owner ${key}\n"
    "owner namespaces=\"file\" ${key}\n"
    "owner cert-authority,namespaces=\"git\" ${key}\n"
    "owner namespaces=\"git\" ${key}\nssh-rsa AAAA\n"
  ];
in
assert lib.assertMsg (
  !lib.any usable unusable
) "closure-publisher-assertions: an unusable signers file passed";
{
  closure-publisher-assertions =
    assertionCheck "closure-publisher-assertions" host
      {
        homelab.closurePublisher = {
          enable = true;
          gitHostKey = key;
          signersFile = signers "owner namespaces=\"git\" ${key}\n";
        };
      }
      {
        "needs release keys".homelab.closurePublisher.signersFile = lib.mkForce (
          signers (lib.last unusable)
        );
        "has no host key for minz-git-0".homelab.closurePublisher.gitHostKey = lib.mkForce "";
        "must not be a trusted Nix user" = map (user: { nix.settings.trusted-users = [ user ]; }) [
          "*"
          "closure-publisher"
          "@closure-publisher"
        ];
      };
}
