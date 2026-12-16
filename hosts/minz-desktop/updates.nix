{ config, pkgs, ... }:
let
  llm-agents-update = pkgs.writeShellApplication {
    name = "llm-agents-update";
    runtimeInputs = [
      config.nix.package
      pkgs.coreutils
      pkgs.git
      pkgs.jq
      pkgs.procps
      pkgs.util-linux
    ];
    text = builtins.readFile ./llm-agents-update.sh;
  };
  desktop-update-check = pkgs.writeShellApplication {
    name = "desktop-update-check";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.jq
    ];
    text = builtins.readFile ./desktop-update-check.sh;
  };
in
{
  systemd.services.llm-agents-update = {
    description = "Update llm-agents and switch the desktop";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${llm-agents-update}/bin/llm-agents-update";
    };
  };

  systemd.timers.llm-agents-update = {
    description = "Daily llm-agents update";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "10min";
    };
  };

  home-manager.users.minz1 = {
    systemd.user.services.desktop-update-check = {
      Unit.Description = "Check for newer nixpkgs, home-manager and NixOS-WSL";
      Service = {
        Type = "oneshot";
        ExecStart = "${desktop-update-check}/bin/desktop-update-check";
      };
    };

    systemd.user.timers.desktop-update-check = {
      Unit.Description = "Weekly desktop update check";
      Timer = {
        OnCalendar = "weekly";
        Persistent = true;
      };
      Install.WantedBy = [ "timers.target" ];
    };
  };
}
