{
  pkgs,
  topology,
  home-manager,
  rex,
  ...
}:
let
  sshKeys = import ../../common/ssh-keys.nix;
  desktopIp = topology.nodes.minz-desktop.networks.mgmt.ip;
  iphoneIp = topology.nodes.minz-iphone.networks.dev.ip;
in
{
  imports = [ home-manager.nixosModules.home-manager ];

  system.stateVersion = "26.05";

  time.timeZone = "America/New_York";

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  programs.fish.enable = true;
  documentation.man.cache.enable = false;
  programs.nix-ld.enable = true;

  environment.interactiveShellInit = ''
    if [ -n "$REX_BIN_DIR" ]; then
      export PATH="$REX_BIN_DIR:$PATH"
    fi
  '';

  users.users.dev = {
    isNormalUser = true;
    uid = 1001;
    group = "users";
    shell = pkgs.fish;
    linger = true;
    openssh.authorizedKeys.keys = sshKeys.minz1 ++ sshKeys.iphone;
  };

  services.openssh.settings.AllowUsers = [
    "minz1@${desktopIp}"
    "dev@${desktopIp}"
    "dev@${iphoneIp}"
  ];

  environment.persistence."/persist".directories = [
    {
      directory = "/home/dev";
      user = "dev";
      group = "users";
      mode = "0700";
    }
    {
      directory = "/tmp";
      user = "root";
      group = "root";
      mode = "1777";
    }
  ];

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    extraSpecialArgs = { inherit rex; };
    users.dev = {
      imports = [ ../../modules/home/dev.nix ];
      home.stateVersion = "26.05";
    };
  };
}
