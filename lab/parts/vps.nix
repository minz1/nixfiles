{
  authorities,
  identities,
  pkgs,
  roles,
}:
let
  account = "broker-deploy";
  shell = pkgs.writeShellScriptBin "lab-login" ''echo "$SSH_CONNECTION"'';
in
{
  imports = [ roles.clients ];
  services.openssh = {
    enable = true;
    extraConfig = authorities.matchBlock;
  };
  security.pam.services = authorities.pamServices;
  users.groups.${account} = { };
  users.users.${account} = {
    isNormalUser = true;
    group = account;
    shell = "${shell}/bin/lab-login";
  };
  environment.etc = {
    "ssh/broker_ca/user_ca.pub" = {
      mode = "0444";
      text = "${identities.ssh.user-ca.public}\n";
    };
    "ssh/broker_principals/${account}" = {
      mode = "0444";
      text = "${account}-minz-vultr-nix-1\n";
    };
  };
}
