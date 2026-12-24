{ lib, topology }:

let
  inherit (topology) nodes;
  kind = wanted: lib.attrNames (lib.filterAttrs (_: n: n.kind == wanted) nodes);
  quoted = lib.concatMapStringsSep " " builtins.toJSON;
in
{
  provisioner = jwk: {
    type = "JWK";
    name = "broker-ssh";
    key = jwk;
    claims = {
      enableSSHCA = true;
      minUserSSHCertDuration = "5m";
      defaultUserSSHCertDuration = "5m";
      maxUserSSHCertDuration = "5m";
    };
    options = {
      x509.template = "{{ fail \"x509 disabled\" }}";
      ssh.templateFile = "/etc/step-ca/templates/broker-ssh.tpl";
    };
  };

  template =
    {
      allowActivate,
      allowOps,
      brokeredHosts,
    }:
    let
      values = {
        allowActivate = lib.boolToString allowActivate;
        allowOps = lib.boolToString allowOps;
        bridgeSource = builtins.toJSON "${nodes.minz-broker-0.networks.incus_bridge.ip}/32";
        brokeredHosts = quoted brokeredHosts;
        containerHosts = quoted (kind "incus-container");
        profiles = quoted ([ "deploy" ] ++ lib.optional allowOps "ops");
        routedHosts = quoted (kind "vps");
        routedSource = builtins.toJSON "${nodes.minz-home-nix-0.networks.mgmt.ip}/32";
      };
    in
    lib.replaceStrings (map (name: "@${name}@") (lib.attrNames values)) (lib.attrValues values) (
      builtins.readFile ./broker-ssh.tpl
    );
}
