{
  lib,
  pkgs,
  llm-agents,
  rex,
  topology,
  ...
}:
let
  atticHost = topology.services.attic.host;
  atticIp = topology.nodes.${atticHost}.networks.incus_bridge.ip;
  devIp = topology.nodes.minz-dev-0.networks.incus_bridge.ip;
  win-browser = pkgs.writeShellScriptBin "win-browser" ''
    exec /mnt/c/Windows/System32/rundll32.exe url.dll,FileProtocolHandler "$@"
  '';
in
{
  wsl.enable = true;
  wsl.defaultUser = "minz1";

  time.timeZone = "America/New_York";

  wsl.wslConf.network.generateHosts = false;
  wsl.extraBin = [ { src = "${pkgs.coreutils}/bin/cp"; } ];

  users.users.minz1 = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    shell = pkgs.fish;
    linger = true;
  };

  programs.fish.enable = true;
  documentation.man.cache.enable = false;

  environment.interactiveShellInit = ''
    if [ -n "$REX_BIN_DIR" ]; then
      export PATH="$REX_BIN_DIR:$PATH"
    fi
  '';

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  nix.settings.substituters = [
    "https://cache.nixos.org/"
    "https://${atticHost}.internal/homelab"
    "https://cache.numtide.com"
  ];
  nix.settings.trusted-public-keys = [
    "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
    "homelab:/832u4B/jZREiimqBzchHGyXQZaUVKoG4TlO/nUJh10="
    "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
  ];

  networking.hosts.${atticIp} = [ "${atticHost}.internal" ];

  programs.ssh.knownHosts.router = {
    hostNames = [
      "192.168.0.1"
      "router.minz1.com"
    ];
    publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICuFebCBbHqhnZCzFrebryLVfS8lyfRfLI27hQk5U7jc";
  };

  security.pki.certificateFiles = [ ../minz-pki-0/root_ca.crt ];

  programs.nix-ld.enable = true;

  nixpkgs.config.allowUnfreePredicate =
    pkg:
    builtins.elem (lib.getName pkg) [
      "claude-code"
    ];

  home-manager.useGlobalPkgs = true;
  home-manager.useUserPackages = true;
  home-manager.extraSpecialArgs = { inherit rex; };

  home-manager.users.minz1 = {
    imports = [ ../../modules/home/dev.nix ];

    home.stateVersion = "26.05";

    home.packages = with pkgs; [
      go
      nodejs
      fastfetch
      bubblewrap
      win-browser
      tmux
      uv
      gh
      llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.antigravity-cli
    ];

    home.sessionPath = [ "$HOME/.local/bin" ];

    home.sessionVariables = {
      BROWSER = "win-browser";
      SSH_ASKPASS_REQUIRE = "never";
    };

    programs.java = {
      enable = true;
      package = pkgs.temurin-bin-25;
    };

    home.file.".jdks/temurin-25".source = pkgs.temurin-bin-25;

    programs.fish = {
      shellAbbrs = {
        nrs = "sudo nixos-rebuild switch --flake ~/projects/nixfiles#minz-desktop";
      };

      interactiveShellInit = lib.mkAfter ''
        for f in ~/.cache/claude-code-update ~/.cache/codex-update
          if test -s $f
            set_color yellow; cat $f; set_color normal
          end
        end

        if isatty stdin; and set -q SSH_AUTH_SOCK
          ssh-add -l >/dev/null 2>&1
          if test $status -eq 1
            ssh-add ~/.ssh/id_ed25519
          end
        end
      '';
    };

    programs.ssh.settings = {
      router = {
        header = "Host 192.168.0.1 router.minz1.com";
        User = "root";
        IdentityFile = "~/.ssh/id_ed25519";
        IdentitiesOnly = true;
      };
      minz-dev-0 = {
        HostName = devIp;
        User = "dev";
        IdentityFile = "~/.ssh/id_ed25519";
        IdentitiesOnly = true;
      };
      fleet = {
        header = "Host 10.8.0.* 10.10.0.* 192.168.0.5";
        User = "minz1";
        IdentityFile = "~/.ssh/id_ed25519";
        IdentitiesOnly = true;
      };
    };

    services.ssh-agent.enable = true;

    programs.neovim.initLua = lib.mkAfter ''
      local paste = 'powershell.exe -NoLogo -NoProfile -c [Console]::Out.Write($(Get-Clipboard -Raw).tostring().replace("`r", ""))'
      vim.g.clipboard = {
        name  = "WslClipboard",
        copy  = { ["+"] = "clip.exe", ["*"] = "clip.exe" },
        paste = { ["+"] = paste, ["*"] = paste },
        cache_enabled = 0,
      }
    '';

    systemd.user.services.claude-code-update-check = {
      Unit.Description = "Check llm-agents.nix for a newer Claude Code";
      Service = {
        Type = "oneshot";
        ExecStart = toString (
          pkgs.writeShellScript "claude-code-update-check" ''
            set -eu
            have=${llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-code.version}
            new=$(/run/current-system/sw/bin/nix eval --refresh --raw github:numtide/llm-agents.nix#packages.${pkgs.stdenv.hostPlatform.system}.claude-code.version)
            out="$HOME/.cache/claude-code-update"
            if [ "$new" != "$have" ] && [ "$(printf '%s\n%s\n' "$have" "$new" | ${pkgs.coreutils}/bin/sort -V | ${pkgs.coreutils}/bin/tail -1)" = "$new" ]; then
              ${pkgs.coreutils}/bin/mkdir -p "$HOME/.cache"
              echo "Claude Code $new available (have $have): nix flake update llm-agents --flake ~/projects/nixfiles && nrs" > "$out"
            else
              ${pkgs.coreutils}/bin/rm -f "$out"
            fi
          ''
        );
      };
    };
    systemd.user.timers.claude-code-update-check = {
      Unit.Description = "Daily Claude Code update check";
      Timer = {
        OnCalendar = "daily";
        Persistent = true;
        OnStartupSec = "5min";
      };
      Install.WantedBy = [ "timers.target" ];
    };

    programs.claude-code = {
      enable = true;
      package = llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-code;
      mutableSettings = true;
      settings = {
        theme = "dark";
        permissions.deny = [
          "Read(./.env)"
          "Read(./secrets/**)"
          "Bash(curl:*)"
          "WebSearch"
        ];
        permissions.allow = [
          "mcp__kagi__kagi_search_fetch"
          "mcp__kagi__kagi_extract"
        ];
      };
    };

    systemd.user.services.codex-update-check = {
      Unit.Description = "Check llm-agents.nix for a newer Codex";
      Service = {
        Type = "oneshot";
        ExecStart = toString (
          pkgs.writeShellScript "codex-update-check" ''
            set -eu
            have=${llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.codex.version}
            new=$(/run/current-system/sw/bin/nix eval --refresh --raw github:numtide/llm-agents.nix#packages.${pkgs.stdenv.hostPlatform.system}.codex.version)
            out="$HOME/.cache/codex-update"
            if [ "$new" != "$have" ] && [ "$(printf '%s\n%s\n' "$have" "$new" | ${pkgs.coreutils}/bin/sort -V | ${pkgs.coreutils}/bin/tail -1)" = "$new" ]; then
              ${pkgs.coreutils}/bin/mkdir -p "$HOME/.cache"
              echo "Codex $new available (have $have): nix flake update llm-agents --flake ~/projects/nixfiles && nrs" > "$out"
            else
              ${pkgs.coreutils}/bin/rm -f "$out"
            fi
          ''
        );
      };
    };
    systemd.user.timers.codex-update-check = {
      Unit.Description = "Daily Codex update check";
      Timer = {
        OnCalendar = "daily";
        Persistent = true;
        OnStartupSec = "5min";
      };
      Install.WantedBy = [ "timers.target" ];
    };

    programs.codex = {
      enable = true;
      package = llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.codex;
    };

    programs.opencode.enable = true;

    home.file.".claude/CLAUDE.md".text = ''
      # Global preferences
      - Prefer rg over grep, fd over find.
      - This is a NixOS + Home Manager machine; never edit generated files
        under /nix/store. System config lives in ~/projects/nixfiles;
        rebuild with `sudo nixos-rebuild switch --flake ~/projects/nixfiles#minz-desktop`.
      - For web search use the Kagi MCP (mcp__kagi__kagi_search_fetch, and
        mcp__kagi__kagi_extract to read a page). The built-in WebSearch is disabled.
      - No code comments, including `shortcut:` markers. Rationale goes in
        commit messages and docs.
      - Commit messages say what changed in plain words: no internal tracking
        IDs (roadmap IDs, run items, ship names, phases) and no Co-Authored-By
        or other attribution trailers.
    '';
  };

  system.stateVersion = "26.05";
}
