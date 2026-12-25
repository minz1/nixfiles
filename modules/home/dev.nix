{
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

  programs.zsh = {
    enable = true;
    enableCompletion = true;
    completionInit = ''
      autoload -Uz compinit
      () {
        setopt local_options extended_glob
        local -a stale=( "''${ZDOTDIR:-$HOME}/.zcompdump"(#qN.mh+24) )
        if [[ ! -f "''${ZDOTDIR:-$HOME}/.zcompdump" ]] || (( ''${#stale} )); then
          compinit
        else
          compinit -C
        fi
      }
    '';
    autosuggestion.enable = true;
    syntaxHighlighting.enable = true;
    historySubstringSearch.enable = true;

    history = {
      size = 50000;
      save = 50000;
      ignoreDups = true;
      ignoreAllDups = true;
      ignoreSpace = true;
      share = true;
      extended = true;
    };

    plugins = [
      {
        name = "zsh-autopair";
        src = pkgs.zsh-autopair;
        file = "share/zsh/zsh-autopair/autopair.zsh";
      }
    ];

    shellAliases = {
      g = "git";
      gs = "git status";
      gd = "git diff";
      ga = "git add";
      gc = "git commit";
      gp = "git push";
      gl = "git log --oneline --graph --decorate";
      nd = "nix develop";
      ll = "eza -la --icons --git";
      la = "eza -a --icons --git";
      lt = "eza --tree --level=2 --icons";
    };

    initContent = ''
      setopt AUTO_CD INTERACTIVE_COMMENTS HIST_VERIFY

      zstyle ':completion:*' matcher-list 'm:{a-z}={A-Za-z}'
      zstyle ':completion:*' menu select

      bindkey '^[[1;5C' forward-word
      bindkey '^[[1;5D' backward-word
      bindkey '^[[H' beginning-of-line
      bindkey '^[[F' end-of-line
      bindkey '^[[3~' delete-char

      if [ -n "''${REX_BIN_DIR:-}" ]; then
        export PATH="$REX_BIN_DIR:$PATH"
      fi
    '';
  };

  programs.starship = {
    enable = true;
    enableZshIntegration = true;
    settings = {
      add_newline = true;
      format = "$username$hostname$directory$git_branch$git_status$nix_shell$cmd_duration$fill$time$line_break$character";
      fill.symbol = " ";
      character = {
        success_symbol = "[❯](bold cyan)";
        error_symbol = "[❯](bold red)";
      };
      directory = {
        style = "bold blue";
        truncation_length = 4;
        truncate_to_repo = true;
      };
      git_branch = {
        symbol = " ";
        style = "bold purple";
      };
      git_status.style = "bold yellow";
      nix_shell = {
        symbol = "❄ ";
        style = "bold cyan";
        format = "[$symbol$state]($style) ";
      };
      cmd_duration = {
        min_time = 2000;
        style = "bold yellow";
      };
      time = {
        disabled = false;
        format = "[$time](dimmed white)";
        time_format = "%H:%M";
      };
    };
  };

  programs.fzf = {
    enable = true;
    enableZshIntegration = true;
  };
  programs.zoxide = {
    enable = true;
    enableZshIntegration = true;
  };
  programs.eza = {
    enable = true;
    enableZshIntegration = true;
    git = true;
    icons = "auto";
  };
  programs.bat.enable = true;
  programs.nix-your-shell = {
    enable = true;
    enableZshIntegration = true;
  };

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
    includes = [
      {
        condition = "gitdir:~/projects/nixfiles/";
        contents.core.hooksPath = "/etc/git-hooks";
      }
    ];
  };
}
