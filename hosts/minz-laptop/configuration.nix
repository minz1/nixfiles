{
  lib,
  pkgs,
  topology,
  ...
}:
let
  inherit (topology.contracts) publicHosts;
  inherit (topology.contracts.oidc.opkssh) clientId redirectUris;
  fleetNodes = lib.filterAttrs (_: node: node.kind != "device") topology.nodes;
  breakglassHosts = lib.mapAttrs' (
    name: node:
    lib.nameValuePair "breakglass-${name}" {
      HostName = (node.networks.mgmt or node.networks.incus_bridge).ip;
      User = node.sshUser;
      IdentityFile = "~/.ssh/id_ed25519_breakglass";
      IdentitiesOnly = true;
    }
  ) fleetNodes;
in
{
  imports = [ ../../modules/nixos/wsl-common.nix ];

  networking.hostName = "minz-laptop";
  homelab.wsl.flakeHost = "minz-laptop";

  home-manager.users.minz1 = {
    home.packages = [ pkgs.opkssh ];

    home.file.".opk/config.yml".source = (pkgs.formats.yaml { }).generate "opkssh-client.yml" {
      default_provider = "authentik";
      providers = [
        {
          alias = "authentik";
          issuer = "https://${publicHosts.auth}/application/o/${clientId}/";
          client_id = clientId;
          scopes = "openid email";
          redirect_uris = redirectUris;
        }
      ];
    };

    home.sessionVariables.SKIP_ATTIC_PUSH = "1";

    programs.ssh.settings = breakglassHosts // {
      fleet = {
        header = "Host 10.8.0.* 10.10.0.* minz-*";
        User = "minz1";
        IdentityFile = "~/.ssh/id_ecdsa";
        IdentitiesOnly = true;
      };
      "git.minz1.com" = {
        User = "git";
        IdentityFile = "~/.ssh/id_ed25519_forgejo";
        IdentitiesOnly = true;
      };
    };
  };

  system.stateVersion = "26.05";
}
