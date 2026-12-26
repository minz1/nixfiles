{ config, lib, ... }:
let
  agentHost = config.homelab.agentHost or { };
  publisher = config.homelab.closurePublisher or { };
  wanted =
    (agentHost.enable or false && agentHost.allowBrokerApi or false) || publisher.enable or false;
in
{
  config = lib.mkIf wanted {
    environment.etc."ssl/internal-ca.crt" = {
      text = lib.mkDefault (lib.concatMapStrings builtins.readFile (import ../../common/internal-ca.nix));
      mode = lib.mkDefault "0444";
    };
  };
}
