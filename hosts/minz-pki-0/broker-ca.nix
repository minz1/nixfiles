{
  config,
  lib,
  topology,
  fleet,
  ...
}:

let
  inherit (lib) mkOption types;
  cfg = config.homelab.brokerCa;
  sshTemplate = (import ./broker-ssh.nix { inherit lib topology; }).template {
    inherit (cfg) allowActivate allowOps brokeredHosts;
  };
  mayBeBrokered =
    name:
    topology.nodes ? ${name}
    && topology.nodes.${name}.kind != "device"
    && !lib.elem "control-plane" (topology.nodes.${name}.roles or [ ]);
  publicFields = [
    "alg"
    "crv"
    "kid"
    "kty"
    "use"
    "x"
    "y"
  ];
  jwk = lib.optionalAttrs (cfg.jwk != null) cfg.jwk;
in
{
  options.homelab.brokerCa = {
    enable = lib.mkEnableOption "the broker-ssh provisioner and the SSH user CA of step-ca";
    allowOps = mkOption {
      type = types.bool;
      default = false;
      description = "Issue ops certificates for unit-start and unit-restart.";
    };
    allowActivate = mkOption {
      type = types.bool;
      default = false;
      description = "Issue deploy certificates for activate and confirm, not only for status.";
    };
    brokeredHosts = mkOption {
      type = types.listOf types.str;
      default = fleet.withRole "brokered";
      defaultText = lib.literalExpression ''fleet.withRole "brokered"'';
      description = "Hosts a certificate may name.";
    };
    jwk = mkOption {
      type = types.nullOr (types.attrsOf types.str);
      default = null;
      description = "Public half of the key that signs the broker's tokens.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.enable || !(cfg.allowOps || cfg.allowActivate);
          message = "homelab.brokerCa: allowOps and allowActivate do nothing without enable.";
        }
      ];
    }
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = cfg.jwk != null;
          message = "homelab.brokerCa.enable needs homelab.brokerCa.jwk.";
        }
        {
          assertion = lib.subtractLists publicFields (lib.attrNames jwk) == [ ];
          message = "homelab.brokerCa.jwk may only hold the public fields ${lib.concatStringsSep ", " publicFields}.";
        }
        {
          assertion =
            cfg.jwk == null
            || (
              lib.elem (jwk.kty or "") [
                "EC"
                "OKP"
              ]
              && lib.all (field: jwk.${field} or "" != "") (
                [
                  "crv"
                  "kid"
                  "x"
                ]
                ++ lib.optional (jwk.kty == "EC") "y"
              )
            );
          message = "homelab.brokerCa.jwk must be an EC or OKP key with crv, kid and x, and an EC key also with y.";
        }
        {
          assertion = lib.all mayBeBrokered cfg.brokeredHosts;
          message = "homelab.brokerCa.brokeredHosts names a device, a control-plane host or an unknown host.";
        }
      ];

      environment.etc."step-ca/templates/broker-ssh.tpl".text = sshTemplate;

      systemd.services.step-ca = {
        restartTriggers = [ sshTemplate ];
        serviceConfig = {
          LoadCredential = lib.mkForce [
            "intermediate_password:${config.sops.secrets.step_ca_password.path}"
            "ssh_user_ca:/persist/etc/step-ca-ssh/user_ca"
          ];
          LogRateLimitIntervalSec = 0;
        };
      };
    })
  ];
}
