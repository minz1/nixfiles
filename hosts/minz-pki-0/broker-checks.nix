{
  assertionCheck,
  host,
  lib,
  pkgs,
  topology,
}:

let
  mayBeBrokered = n: n.kind != "device" && !lib.elem "control-plane" (n.roles or [ ]);
  brokeredHosts = lib.attrNames (lib.filterAttrs (_: mayBeBrokered) topology.nodes);
  jwk = {
    alg = "ES256";
    crv = "P-256";
    kid = "check";
    kty = "EC";
    use = "sig";
    x = "x";
    y = "y";
  };
  open = {
    homelab.brokerCa = {
      enable = true;
      inherit brokeredHosts jwk;
    };
    homelab.brokerEvidence.enable = true;
  };
  enabled = (host.extendModules { modules = [ open ]; }).config;
  failed = map (a: a.message) (lib.filter (a: !a.assertion) enabled.assertions);

  sshTemplate =
    name: switches:
    pkgs.runCommand "broker-ssh-template-${name}"
      {
        nativeBuildInputs = [
          (pkgs.python3.withPackages (ps: [ ps.cryptography ]))
          pkgs.broker-evidence
          pkgs.step-ca
        ];
        given = builtins.toJSON (
          switches
          // {
            inherit (enabled.services.step-ca) settings;
            template = (import ./broker-ssh.nix { inherit lib topology; }).template (
              switches // { inherit brokeredHosts; }
            );
          }
        );
        passAsFile = [ "given" ];
      }
      ''
        python3 ${./broker-ssh-test.py} "$givenPath"
        touch $out
      '';
in
{
  broker-pki-open =
    lib.throwIfNot (failed == [ ])
      "minz-pki-0 with the broker's switches on: ${lib.concatStringsSep "; " failed}"
      (pkgs.runCommand "broker-pki-open" { } "touch $out");
  broker-pki-assertions = assertionCheck "broker-pki-assertions" host open {
    "needs homelab.brokerCa.jwk".homelab.brokerCa.jwk = lib.mkForce null;
    "may only hold the public fields".homelab.brokerCa.jwk.d = "x";
    "must be an EC or OKP key" = map (jwk: { homelab.brokerCa = { inherit jwk; }; }) (
      [
        (lib.mkForce { })
        { kty = lib.mkForce "RSA"; }
        (lib.mkForce (removeAttrs jwk [ "y" ]))
        (lib.mkForce {
          kty = "OKP";
          inherit (jwk) kid x;
        })
      ]
      ++ map (field: { ${field} = lib.mkForce ""; }) [
        "crv"
        "kid"
        "x"
        "y"
      ]
    );
    "names a device, a control-plane host".homelab.brokerCa.brokeredHosts = [ "minz-pki-0" ];
    "do nothing without enable".homelab.brokerCa = {
      enable = lib.mkForce false;
      allowOps = true;
    };
    "which makes step-ca log JSON".homelab.brokerCa.enable = lib.mkForce false;
    "is open to every source".networking.firewall.allowedTCPPorts = [ 9444 ];
    "needs that firewall backend".networking.nftables.enable = true;
  };
  broker-ssh-template-status = sshTemplate "status" {
    allowActivate = false;
    allowOps = false;
  };
  broker-ssh-template-ops = sshTemplate "ops" {
    allowActivate = false;
    allowOps = true;
  };
  broker-ssh-template-activate = sshTemplate "activate" {
    allowActivate = true;
    allowOps = true;
  };
}
