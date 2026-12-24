{ config, lib, ... }:

let
  roots = import ../../common/internal-ca.nix;
in
{
  options.homelab.internalCa.consumers = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    description = "Services that load the internal CA once at startup, so they restart when the bundle changes.";
  };

  config = {
    security.pki.certificateFiles = roots;

    environment.etc."ssl/internal-ca.crt" = {
      text = lib.concatMapStrings builtins.readFile roots;
      mode = "0444";
    };

    homelab.internalCa.consumers = [
      "alloy"
      "prometheus-node-exporter"
    ]
    ++ lib.optional config.services.caddy.enable "caddy";

    systemd.services = lib.genAttrs config.homelab.internalCa.consumers (_: {
      restartTriggers = [ config.environment.etc."ssl/internal-ca.crt".source ];
    });
  };
}
