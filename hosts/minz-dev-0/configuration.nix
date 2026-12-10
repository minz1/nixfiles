{
  config,
  lib,
  pkgs,
  topology,
  home-manager,
  llm-agents,
  rex,
  ...
}:
let
  sshKeys = import ../../common/ssh-keys.nix;
  desktopIp = topology.nodes.minz-desktop.networks.mgmt.ip;
  iphoneIp = topology.nodes.minz-iphone.networks.dev.ip;
  kagiKeyPath = config.sops.secrets.kagi_api_key.path;
  robloxKeyPath = config.sops.secrets.roblox_open_cloud_api_key.path;
  ntfyHost = topology.contracts.publicHosts.ntfy;
  notifyDevCurlrcPath = config.sops.templates."notify-dev-curlrc".path;
  kagiMcp = pkgs.writeShellScriptBin "kagi-mcp" ''
    set -eu
    IFS= read -r KAGI_API_KEY < ${kagiKeyPath}
    export KAGI_API_KEY
    exec ${pkgs.uv}/bin/uvx kagimcp "$@"
  '';
  notifyDev = pkgs.writeShellApplication {
    name = "notify-dev";
    runtimeInputs = with pkgs; [
      curl
      jq
    ];
    text = ''
      title=""
      priority="default"
      tags=""
      click=""
      body=""
      positional=()

      while [ "$#" -gt 0 ]; do
        case "$1" in
          -t|--title)
            [ "$#" -ge 2 ] || { printf 'notify-dev: %s requires a value\n' "$1" >&2; exit 2; }
            title="$2"
            shift 2
            ;;
          -p|--priority)
            [ "$#" -ge 2 ] || { printf 'notify-dev: %s requires a value\n' "$1" >&2; exit 2; }
            priority="$2"
            shift 2
            ;;
          -g|--tags)
            [ "$#" -ge 2 ] || { printf 'notify-dev: %s requires a value\n' "$1" >&2; exit 2; }
            tags="$2"
            shift 2
            ;;
          -c|--click)
            [ "$#" -ge 2 ] || { printf 'notify-dev: %s requires a value\n' "$1" >&2; exit 2; }
            click="$2"
            shift 2
            ;;
          -b|--body)
            [ "$#" -ge 2 ] || { printf 'notify-dev: %s requires a value\n' "$1" >&2; exit 2; }
            body="$2"
            shift 2
            ;;
          -h|--help)
            printf 'Usage: notify-dev [--title STR] [--priority min|low|default|high|urgent|1-5] [--tags CSV] [--click URL] [--body STR] [MESSAGE...]\n'
            exit 0
            ;;
          --)
            shift
            while [ "$#" -gt 0 ]; do
              positional+=("$1")
              shift
            done
            ;;
          -*)
            printf 'notify-dev: unknown option: %s\n' "$1" >&2
            exit 2
            ;;
          *)
            positional+=("$1")
            shift
            ;;
        esac
      done

      if [ -z "$body" ]; then
        if [ "''${#positional[@]}" -gt 0 ]; then
          body="''${positional[*]}"
        elif [ ! -t 0 ]; then
          body="$(cat)"
        fi
      fi

      if [ -z "$body" ] && [ -z "$title" ]; then
        printf 'notify-dev: message body or --title is required\n' >&2
        exit 2
      fi

      case "$priority" in
        min|1) priority_num=1 ;;
        low|2) priority_num=2 ;;
        default|3|"") priority_num=3 ;;
        high|4) priority_num=4 ;;
        max|urgent|5) priority_num=5 ;;
        *)
          printf 'notify-dev: invalid priority: %s\n' "$priority" >&2
          exit 2
          ;;
      esac

      if [ ! -r "${notifyDevCurlrcPath}" ]; then
        printf 'notify-dev: cannot read %s\n' "${notifyDevCurlrcPath}" >&2
        exit 1
      fi

      payload="$(
        jq -nc \
          --arg topic "dev-agents" \
          --arg message "$body" \
          --arg title "$title" \
          --arg tags "$tags" \
          --arg click "$click" \
          --argjson priority "$priority_num" \
          '{topic: $topic, message: $message, priority: $priority}
           + (if $title != "" then {title: $title} else {} end)
           + (if $tags != "" then {tags: ($tags | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)))} else {} end)
           + (if $click != "" then {click: $click} else {} end)'
      )"

      curl -fsS --max-time 15 \
        --config "${notifyDevCurlrcPath}" \
        -H "Content-Type: application/json" \
        --data-binary "$payload" \
        "https://${ntfyHost}" >/dev/null
    '';
  };
in
{
  imports = [ home-manager.nixosModules.home-manager ];

  system.stateVersion = "26.05";

  time.timeZone = "America/New_York";

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    substituters = [ "https://cache.numtide.com" ];
    trusted-public-keys = [
      "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
    ];
    min-free = lib.mkForce (5 * 1024 * 1024 * 1024);
    max-free = lib.mkForce (15 * 1024 * 1024 * 1024);
  };

  nix.gc.options = lib.mkForce "--delete-older-than 7d";

  nixpkgs.config.allowUnfreePredicate =
    pkg:
    builtins.elem (lib.getName pkg) [
      "claude-code"
    ];

  boot.tmp.cleanOnBoot = true;
  systemd.tmpfiles.rules = [
    "e /tmp/claude_wt_* - - - 7d"
  ];

  programs.fish.enable = true;
  documentation.man.cache.enable = false;

  programs.ssh.knownHosts."git.minz1.com" = {
    publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEiNsLA9PhsTGg6i4uAHGmJOEZS4J4oUQlUwNunepkx3";
  };

  hardware.graphics = {
    enable = true;
    extraPackages = with pkgs; [
      intel-media-driver
      vpl-gpu-rt
    ];
  };

  services.robloxassetpreviewer = {
    enable = true;
    userService = false;
    user = "dev";
  };
  systemd.services.robloxassetpreviewer.environment.PREVIEWER_BASE_PATH = "/robloxpreview";

  homelab.internalProxy.servers.dev = {
    port = topology.services.dev-caddy.port;
    clientAuth = "require";
    allowedClientNodes = [ "minz-vultr-nix-1" ];
    routes = [
      {
        match = [
          {
            host = [ topology.contracts.publicHosts.robloxpreview ];
            path = [ "/robloxpreview" "/robloxpreview/*" ];
          }
        ];
        handle = [
          {
            handler = "reverse_proxy";
            upstreams = [ { dial = "127.0.0.1:8090"; } ];
            headers.request.set."Host" = [ "{http.request.host}" ];
            flush_interval = -1;
          }
        ];
      }
      {
        handle = [
          {
            handler = "static_response";
            status_code = 404;
          }
        ];
      }
    ];
  };
  networking.firewall.allowedTCPPorts = [ topology.services.dev-caddy.port ];

  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    wireplumber.enable = true;
    extraConfig.pipewire."99-headless-sink" = {
      "context.objects" = [
        {
          factory = "adapter";
          args = {
            "factory.name" = "support.null-audio-sink";
            "node.name" = "headless-sink";
            "node.description" = "Headless Virtual Audio Sink";
            "media.class" = "Audio/Sink";
            "audio.position" = [
              "FL"
              "FR"
            ];
            "monitor.channel-volumes" = true;
            "monitor.passthrough" = true;
            "priority.session" = 1000;
            "priority.driver" = 1000;
          };
        }
      ];
    };
  };

  environment.variables.XKB_CONFIG_ROOT = "${pkgs.xkeyboard-config}/share/X11/xkb";

  programs.nix-ld = {
    enable = true;
    libraries = with pkgs; [
      stdenv.cc.cc
      zlib
      openssl
      icu
      glib
      libGL
      vulkan-loader
      wayland
      libxkbcommon
      libx11
      libxcursor
      libxdamage
      libxi
      libxinerama
      libxrandr
      libxrender
      libxext
      libxfixes
      libxcb
      dbus
      fontconfig
      freetype
      expat
      alsa-lib
      libpulseaudio
    ];
  };

  environment.interactiveShellInit = ''
    if [ -n "$REX_BIN_DIR" ]; then
      export PATH="$REX_BIN_DIR:$PATH"
    fi
  '';

  sops.secrets.kagi_api_key = {
    owner = "dev";
    mode = "0400";
  };

  sops.secrets.roblox_open_cloud_api_key = {
    owner = "dev";
    mode = "0400";
  };

  sops.secrets.ntfy_dev_agents_password = {
    owner = "dev";
    mode = "0400";
  };

  sops.templates."notify-dev-curlrc" = {
    owner = "dev";
    mode = "0400";
    content = ''
      user = "devagents:${config.sops.placeholder.ntfy_dev_agents_password}"
    '';
  };

  users.users.dev = {
    isNormalUser = true;
    uid = 1001;
    group = "users";
    extraGroups = [
      "render"
      "video"
    ];
    shell = pkgs.fish;
    linger = true;
    openssh.authorizedKeys.keys = sshKeys.minz1 ++ sshKeys.iphone;
  };

  services.openssh = {
    settings = {
      AllowUsers = [
        "minz1@${desktopIp}"
        "dev@${desktopIp}"
        "dev@${iphoneIp}"
      ];
      Ciphers = [
        "chacha20-poly1305@openssh.com"
        "aes256-gcm@openssh.com"
        "aes128-gcm@openssh.com"
      ];
      Macs = [
        "hmac-sha2-512-etm@openssh.com"
        "hmac-sha2-256-etm@openssh.com"
        "umac-128-etm@openssh.com"
        "hmac-sha2-256"
      ];
    };
    extraConfig = ''
      Match User dev Address ${desktopIp}
        AllowTcpForwarding yes
        GatewayPorts no
        PermitOpen 127.0.0.1:34872 127.0.0.1:5900 127.0.0.1:6080 127.0.0.1:8090
        PermitListen 127.0.0.1:*
    '';
  };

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
    extraSpecialArgs = {
      inherit
        llm-agents
        rex
        ;
    };
    users.dev =
      { lib, ... }:
      {
        imports = [
          ../../modules/home/dev.nix
          ../../modules/home/agents.nix
        ];

        home.stateVersion = "26.05";

        home.packages = with pkgs; [
          go
          rojo
          luau-lsp
          selene
          stylua
          lune
          wally
          blender
          xvfb-run
          vulkan-tools
          mesa-demos
          gamescope
          sway
          wayvnc
          wf-recorder
          grim
          libva-utils
          pulseaudio
          pciutils
          ffmpeg
          imagemagick
          (python3.withPackages (ps: [
            ps.numpy
            ps.pillow
          ]))
          kagiMcp
          notifyDev
        ];

        home.sessionPath = [ "$HOME/.local/bin" ];

        home.sessionVariables = {
          SSH_ASKPASS_REQUIRE = "never";
          ROBLOX_OPEN_CLOUD_API_KEY_FILE = robloxKeyPath;
        };

        programs.ssh.settings."git.minz1.com" = {
          User = "git";
          IdentityFile = "~/.ssh/id_ed25519";
          IdentitiesOnly = true;
        };

        programs.mcp = {
          enable = true;
          servers.kagi = {
            command = "${pkgs.uv}/bin/uvx";
            args = [ "kagimcp" ];
            env.KAGI_API_KEY.file = kagiKeyPath;
          };
        };

        programs.claude-code.enableMcpIntegration = true;
        programs.codex.enableMcpIntegration = true;
        programs.opencode.enableMcpIntegration = true;

        programs.fish.interactiveShellInit = lib.mkAfter ''
          if test -r ${robloxKeyPath}
            set -gx ROBLOX_OPEN_CLOUD_API_KEY (string trim < ${robloxKeyPath})
          end
        '';

        programs.bash.initExtra = lib.mkAfter ''
          if [ -r ${robloxKeyPath} ]; then
            IFS= read -r ROBLOX_OPEN_CLOUD_API_KEY < ${robloxKeyPath}
            export ROBLOX_OPEN_CLOUD_API_KEY
          fi
        '';

        home.activation.antigravityMcp = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          if [ -z "''${DRY_RUN:-}" ]; then
            cfg="$HOME/.gemini/config/mcp_config.json"
            ${pkgs.coreutils}/bin/mkdir -p "$HOME/.gemini/config"
            tmp="$(${pkgs.coreutils}/bin/mktemp "$HOME/.gemini/config/.mcp_config.json.XXXXXX")"
            if [ -s "$cfg" ]; then
              ${pkgs.jq}/bin/jq --arg cmd "${kagiMcp}/bin/kagi-mcp" '.mcpServers.kagi = { command: $cmd }' "$cfg" > "$tmp"
            else
              ${pkgs.jq}/bin/jq -n --arg cmd "${kagiMcp}/bin/kagi-mcp" '{ mcpServers: { kagi: { command: $cmd } } }' > "$tmp"
            fi
            ${pkgs.coreutils}/bin/chmod 600 "$tmp"
            ${pkgs.coreutils}/bin/mv "$tmp" "$cfg"
          fi
        '';

        home.file.".claude/CLAUDE.md".text = ''
          # Global preferences
          - Prefer rg over grep, fd over find. Use explicit `nix develop` (no direnv).
          - This is a headless NixOS + Home Manager dev VM (`minz-dev-0`); never edit
            generated files under /nix/store. System config lives in the nixfiles repo
            and is deployed from `minz-desktop`.
          - For web search use the Kagi MCP (`kagi_search_fetch` and `kagi_extract`).
            The built-in WebSearch is disabled.
          - No code comments, including `shortcut:` markers. Rationale goes in commit
            messages and docs.
          - Commit messages say what changed in plain words: no internal tracking IDs
            and no Co-Authored-By or other attribution trailers.
        '';
      };
  };
}
