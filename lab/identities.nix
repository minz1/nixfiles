{ lib }:
let
  known = lib.importJSON ./identities.json;
  inherit (known) certificates;
  subjectMark = "minz-broker lab";
  pemLines = pem: lib.filter (line: lib.stringLength line == 64) (lib.splitString "\n" pem);
in
known
// {
  banned = lib.unique (
    [
      known.seed
      known.age
      subjectMark
    ]
    ++ lib.splitString ":" known.cache_key
    ++ lib.concatMap (c: [ c.sha256 ] ++ pemLines c.pem) (lib.attrValues certificates)
    ++ lib.concatMap (k: [
      k.fingerprint
      (lib.last (lib.splitString " " k.public))
    ]) (lib.attrValues known.ssh)
    ++ lib.concatMap (k: [
      k.credential_id
      k.public_key
    ]) (lib.attrValues known.passkeys)
    ++ lib.concatMap (k: [
      k.kid
      k.x
      k.y
    ]) (lib.attrValues known.jwks)
    ++ lib.concatMap (k: [
      k.id
      k.public_key
    ]) (lib.attrValues known.publishers)
  );
}
