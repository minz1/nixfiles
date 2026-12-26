{
  fixtures,
  identities,
  labTopology,
  lib,
  pkgs,
}:
{
  systemd.network.networks."10-incus_bridge".address = [
    "${labTopology.addresses.edgePublic}/32"
  ];
  environment.systemPackages = [ pkgs.gitMinimal ];
  users.groups.git = { };
  users.users.git = {
    isSystemUser = true;
    group = "git";
    home = "/minz1";
    shell = lib.getExe' pkgs.gitMinimal "git-shell";
    openssh.authorizedKeys.keys = [ identities.ssh.client.public ];
  };
  services.openssh = {
    enable = true;
    settings.PasswordAuthentication = false;
    hostKeys = [
      {
        type = "ed25519";
        path = "/etc/ssh/lab_git_host";
      }
    ];
  };
  system.activationScripts.labGitKeys = ''
    install -D -m 0600 ${fixtures}/ssh-git-host /etc/ssh/lab_git_host
    install -d -m 0700 /root/keys
    install -m 0600 -t /root/keys ${fixtures}/ssh-client ${fixtures}/ssh-release ${fixtures}/ssh-release-wrong
  '';
}
