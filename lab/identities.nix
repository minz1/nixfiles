{ lib }:
let
  known = lib.importJSON ./identities.json;
  inherit (known) certificates;
  subjectMark = "minz-broker lab";
  pemLines = pem: lib.filter (line: lib.stringLength line == 64) (lib.splitString "\n" pem);
  secret_recipients = {
    desktop = "age1fxljlujzz0nhkpay392lrwhdl5nvy43c9dz7ycu97n9j0ftrfccsqkl8n8";
    rpc = "age1hy8vj86ut6ha2j87ffd9atc8f69msp2twl5ssj2vryzqqdag5pzq8kzs0g";
  };
in
known
// {
  inherit secret_recipients;
  banned = lib.unique (
    [
      known.seed
      known.age
      subjectMark
    ]
    ++ lib.splitString ":" known.cache_key
    ++ lib.attrValues secret_recipients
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
