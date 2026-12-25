{
  config,
  lib,
  pkgs,
  llm-agents,
  rex,
  topology,
  ...
}:
let
  cfg = config.homelab.wsl;
  atticHost = topology.services.attic.host;
  atticIp = topology.nodes.${atticHost}.networks.incus_bridge.ip;
  fleetNodes = lib.filterAttrs (_: node: node.kind != "device") topology.nodes;
  wireguardAliases = lib.mapAttrs (_: node: {
    HostName = (node.networks.mgmt or node.networks.incus_bridge).ip;
    User = node.sshUser;
  }) fleetNodes;
  lanBlocks = lib.mapAttrs' (
    name: node:
    lib.nameValuePair "lan-${name}" {
      header = "Host ${node.networks.home_lan.ip}";
      ProxyCommand = "sh -c 'echo \"LAN logins page the owner; use: ssh ${name}\" >&2; exit 1'";
    }
  ) (lib.filterAttrs (_: node: node.networks ? home_lan) fleetNodes);
  win-browser = pkgs.writeShellScriptBin "win-browser" ''
    exec /mnt/c/Windows/System32/rundll32.exe url.dll,FileProtocolHandler "$@"
  '';
in
{
  imports = [ ./agent-host.nix ];

  options.homelab.wsl.flakeHost = lib.mkOption {
    type = lib.types.str;
    description = "nixosConfigurations attribute this machine rebuilds from.";
  };

  config = {
    wsl.enable = true;
    wsl.defaultUser = "minz1";

    time.timeZone = "America/New_York";

    wsl.wslConf.network.generateHosts = false;
    wsl.extraBin = [ { src = "${pkgs.coreutils}/bin/cp"; } ];

    users.users.minz1 = {
      isNormalUser = true;
      extraGroups = [ "wheel" ];
      shell = pkgs.zsh;
      linger = true;
    };

    programs.zsh = {
      enable = true;
      enableGlobalCompInit = false;
    };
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
    nix.settings.max-jobs = "auto";

    nix.settings.substituters = [
      "https://cache.nixos.org/"
      "https://cache.numtide.com"
    ];
    nix.settings.trusted-public-keys = [
      "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
    ];

    environment.etc."git-hooks/commit-msg".source = ../../scripts/commit-msg-check.sh;

    networking.hosts.${atticIp} = [ "${atticHost}.internal" ];

    programs.ssh.knownHosts.router = {
      hostNames = [
        "192.168.0.1"
        "router.minz1.com"
      ];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICuFebCBbHqhnZCzFrebryLVfS8lyfRfLI27hQk5U7jc";
    };

    security.pki.certificateFiles = import ../../common/internal-ca.nix;

    programs.nix-ld.enable = true;

    nixpkgs.config.allowUnfreePredicate =
      pkg:
      builtins.elem (lib.getName pkg) [
        "claude-code"
      ];

    home-manager.useGlobalPkgs = true;
    home-manager.useUserPackages = true;
    home-manager.extraSpecialArgs = {
      inherit
        llm-agents
        rex
        ;
    };

    home-manager.users.minz1 = {
      imports = [
        ../home/dev.nix
        ../home/agents.nix
      ];

      home.stateVersion = "26.05";

      home.packages = with pkgs; [
        go
        fastfetch
        win-browser
      ];

      home.sessionPath = [ "$HOME/.local/bin" ];

      programs.ssh.settings = wireguardAliases // lanBlocks;

      home.sessionVariables = {
        BROWSER = "win-browser";
        SSH_ASKPASS_REQUIRE = "never";
      };

      programs.zsh.shellAliases.nrs = "sudo nixos-rebuild switch --flake ~/projects/nixfiles#${cfg.flakeHost}";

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

      home.file.".claude/CLAUDE.md".text = ''
        # Global preferences
        - Prefer rg over grep, fd over find.
        - This is a NixOS + Home Manager machine; never edit generated files
          under /nix/store. System config lives in ~/projects/nixfiles;
          rebuild with `sudo nixos-rebuild switch --flake ~/projects/nixfiles#${cfg.flakeHost}`.
        - For web search use the Kagi MCP (mcp__kagi__kagi_search_fetch, and
          mcp__kagi__kagi_extract to read a page). The built-in WebSearch is disabled.
        - No code comments, including `shortcut:` markers. Rationale goes in
          commit messages and docs.
        - Commit messages say what changed in plain words: no internal tracking
          IDs (roadmap IDs, run items, ship names, phases) and no Co-Authored-By
          or other attribution trailers.
      '';
    };
  };
}
