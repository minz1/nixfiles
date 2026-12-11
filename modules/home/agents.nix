{
  pkgs,
  llm-agents,
  ...
}:
let
  system = pkgs.stdenv.hostPlatform.system;
in
{
  home.packages = with pkgs; [
    nodejs
    bubblewrap
    tmux
    uv
    gh
    rsync
    curl
    llm-agents.packages.${system}.antigravity-cli
  ];

  programs.claude-code = {
    enable = true;
    package = llm-agents.packages.${system}.claude-code;
    mutableSettings = true;
    settings = {
      theme = "dark";
      attribution = {
        commit = "";
        pr = "";
        sessionUrl = false;
      };
      permissions.deny = [
        "Read(./.env)"
        "Read(./secrets/**)"
        "WebSearch"
      ];
      permissions.allow = [
        "mcp__kagi__kagi_search_fetch"
        "mcp__kagi__kagi_extract"
        "mcp__plugin_hm_kagi__kagi_search_fetch"
        "mcp__plugin_hm_kagi__kagi_extract"
      ];
    };
  };

  programs.codex = {
    enable = true;
    package = llm-agents.packages.${system}.codex;
  };

  programs.opencode.enable = true;
}
