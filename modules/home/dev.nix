{
  lib,
  pkgs,
  rex,
  ...
}:
{
  imports = [ rex.homeManagerModules.default ];

  home.packages = with pkgs; [
    ripgrep
    fd
    jq
  ];

  home.sessionVariables = {
    PAGER = "less -FRX";
  };

  programs.bash.enable = true;

  programs.fish = {
    enable = true;

    plugins = with pkgs.fishPlugins; [
      {
        name = "tide";
        src = tide.src;
      }
      {
        name = "fzf-fish";
        src = fzf-fish.src;
      }
      {
        name = "autopair";
        src = autopair.src;
      }
    ];

    shellAbbrs = {
      g = "git";
      gs = "git status";
      gd = "git diff";
      ga = "git add";
      gc = "git commit";
      gp = "git push";
      gl = "git log --oneline --graph --decorate";
      nd = "nix develop";
    };

    interactiveShellInit = ''
      set -g fish_greeting

      if set -q REX_BIN_DIR
        fish_add_path --path --prepend --move $REX_BIN_DIR
      end
    '';
  };

  programs.fzf = {
    enable = true;
    enableFishIntegration = false;
  };
  programs.zoxide.enable = true;
  programs.eza = {
    enable = true;
    git = true;
  };
  programs.bat.enable = true;
  programs.nix-your-shell.enable = true;

  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;
    settings."*" = {
      ForwardAgent = false;
      AddKeysToAgent = "no";
      Compression = false;
      ServerAliveInterval = 0;
      ServerAliveCountMax = 3;
      HashKnownHosts = false;
      UserKnownHostsFile = "~/.ssh/known_hosts";
      ControlMaster = "no";
      ControlPath = "~/.ssh/master-%r@%n:%p";
      ControlPersist = "no";
    };
  };

  programs.rex.enable = true;
  services.rex.enable = true;

  programs.neovim = {
    enable = true;
    defaultEditor = true;
    viAlias = true;
    vimAlias = true;
    withNodeJs = true;

    extraPackages = with pkgs; [
      nil
      lua-language-server
      gopls
    ];

    plugins = with pkgs.vimPlugins; [
      nvim-lspconfig
      telescope-nvim
      plenary-nvim
    ];

    initLua = ''
      vim.g.mapleader = " "

      vim.opt.number = true
      vim.opt.relativenumber = true
      vim.opt.expandtab = true
      vim.opt.shiftwidth = 2

      vim.lsp.enable({ "nil_ls", "lua_ls", "gopls" })

      local tb = require("telescope.builtin")
      vim.keymap.set("n", "<leader>ff", tb.find_files, { desc = "Find files" })
      vim.keymap.set("n", "<leader>fg", tb.live_grep,  { desc = "Grep" })
      vim.keymap.set("n", "<leader>fb", tb.buffers,    { desc = "Buffers" })
      vim.keymap.set("n", "<leader>fh", tb.help_tags,  { desc = "Help" })
    '';
  };

  programs.git = {
    enable = true;
    settings = {
      user.name = "minz1";
      user.email = "emerytang@gmail.com";
      init.defaultBranch = "main";
      pull.rebase = true;
    };
  };

  programs.direnv = {
    enable = true;
    nix-direnv.enable = true;
  };
}
