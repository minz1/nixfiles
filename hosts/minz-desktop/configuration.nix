{ lib, pkgs, ... }:
{
  imports = [
    ../../modules/nixos/closure-publisher.nix
    ../../modules/nixos/wsl-common.nix
    ./updates.nix
    ./desktop-link.nix
  ];

  homelab.wsl.flakeHost = "minz-desktop";

  home-manager.users.minz1 = {
    programs.java = {
      enable = true;
      package = pkgs.temurin-bin-25;
    };

    home.file.".jdks/temurin-25".source = pkgs.temurin-bin-25;

    programs.zsh.initContent = lib.mkAfter ''
      for f in ~/.cache/llm-agents-update ~/.cache/desktop-updates; do
        if [ -s "$f" ]; then
          printf '\033[33m'
          cat "$f"
          printf '\033[0m'
        fi
      done

      if [ -t 0 ] && [ -n "''${SSH_AUTH_SOCK:-}" ]; then
        ssh-add -l >/dev/null 2>&1
        if [ $? -eq 1 ]; then
          ssh-add ~/.ssh/id_ed25519
        fi
      fi
    '';

    programs.ssh.settings = {
      router = {
        header = "Host 192.168.0.1 router.minz1.com";
        User = "root";
        IdentityFile = "~/.ssh/id_ed25519";
        IdentitiesOnly = true;
      };
      fleet = {
        header = "Host 10.8.0.* 10.10.0.* minz-*";
        User = "minz1";
        IdentityFile = "~/.ssh/id_ed25519";
        IdentitiesOnly = true;
      };
    };
  };

  system.stateVersion = "26.05";
}
