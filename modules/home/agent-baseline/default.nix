{
  config,
  lib,
  pkgs,
  ...
}:
let
  guard = pkgs.writeShellApplication {
    name = "agent-guard";
    runtimeInputs = with pkgs; [
      jq
      git
      gawk
      gnugrep
      coreutils
    ];
    text = builtins.readFile ./agent-guard.sh;
  };
  guardCmd = mode: "${guard}/bin/agent-guard ${mode}";

  skillNames = [
    "ai-orchestrator"
    "game-feel-audio-vfx"
    "game-ui-ux-onboarding"
    "roblox-platform-liveops"
    "socratic-tutor"
    "stylized-3d-roblox-art"
    "tycoon-td-economy"
  ];
  agySkillsDir = "${config.home.homeDirectory}/.gemini/config/skills";

  agyHooks = {
    git-push-wall.PreToolUse = [
      {
        matcher = "run_command";
        hooks = [
          {
            type = "command";
            command = guardCmd "push-wall";
            timeout = 10;
          }
        ];
      }
    ];
    tracked-tests-note.PreToolUse = [
      {
        matcher = "edit_file|write_file";
        hooks = [
          {
            type = "command";
            command = guardCmd "tests-note";
            timeout = 10;
          }
        ];
      }
    ];
    secret-read-deny.PreToolUse = [
      {
        matcher = "read_file|view_file|view_code_item";
        hooks = [
          {
            type = "command";
            command = guardCmd "secret-read";
            timeout = 10;
          }
        ];
      }
    ];
    session-cheat-sheet.SessionStart = [
      {
        type = "command";
        command = "./hooks/session_reminder.sh";
        timeout = 5;
      }
    ];
  };
in
{
  home.packages = [ guard ];

  home.file = {
    ".claude/CLAUDE.md".source = ./global.md;
    ".gemini/config/AGENTS.md" = {
      source = ./global.md;
      force = true;
    };
    ".gemini/config/hooks.json" = {
      text = builtins.toJSON agyHooks;
      force = true;
    };
  }
  // lib.genAttrs (map (n: ".claude/skills/${n}") skillNames) (p: {
    source = config.lib.file.mkOutOfStoreSymlink "${agySkillsDir}/${lib.removePrefix ".claude/skills/" p}";
  });

  programs.claude-code.settings.attribution = {
    commit = "";
    pr = "";
    sessionUrl = false;
  };

  programs.claude-code.settings.hooks.PreToolUse = [
    {
      matcher = "Bash";
      hooks = [
        {
          type = "command";
          command = guardCmd "push-wall";
          timeout = 10;
        }
      ];
    }
    {
      matcher = "Edit|Write|MultiEdit|NotebookEdit";
      hooks = [
        {
          type = "command";
          command = guardCmd "tests-note";
          timeout = 10;
        }
      ];
    }
  ];
}
