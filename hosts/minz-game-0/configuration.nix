{
  hostName,
  config,
  lib,
  pkgs,
  endpoints,
  node,
  topology,
  mkHardened,
  ...
}:

let
  pins = import ../../common/pins.nix;

  gameIp = node.networks.incus_bridge.ip;

  gamePort = topology.services.minecraft.port;
  rconPort = topology.services.minecraft-rcon.port;
  webhookPort = topology.services.game-caddy.port;
  proxyPort = 3128;

  authentikIp = endpoints.authentik.ip;
  authentikPort = endpoints.authentik.port;

  whitelistSyncPort = 8765;

  # subuid-mapped host UID of the JVM's container-internal UID 1000
  minecraftJvmUid = 100000 + 1000 - 1;

  atm10 = import ../../common/atm10.nix;
  dataDir = "/persist/atm10ultimate";
  packDir = "/persist/atm10ultimate-pack";

  inherit (import ../../modules/lib/caddy.nix { inherit lib topology; }) denyUnless;
  exportDir = "/run/whitelist-export";
  whitelistExport = pkgs.writers.writePython3Bin "whitelist-export" { } ''
    import json
    import os
    import re
    import stat
    import sys
    import tempfile

    src = "${dataDir}/whitelist.json"
    dst_dir = "${exportDir}"
    dst = os.path.join(dst_dir, "whitelist.json")
    uuid_re = re.compile(
        r"^([0-9a-fA-F]{32}|"
        r"[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})$"
    )

    fd = os.open(src, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            sys.exit(f"refusing {src}: not a regular file")
        if st.st_size > 1048576:
            sys.exit(f"refusing {src}: exceeds 1 MiB")
        fh = os.fdopen(fd, "rb")
        fd = -1
    finally:
        if fd >= 0:
            os.close(fd)

    with fh:
        raw = fh.read(1048577)
    if len(raw) > 1048576:
        sys.exit(f"refusing {src}: exceeds 1 MiB")
    data = json.loads(raw.decode("utf-8"))
    if not isinstance(data, list):
        sys.exit(f"refusing {src}: top-level value is not an array")
    cleaned = []
    for entry in data:
        if not isinstance(entry, dict):
            sys.exit(f"refusing {src}: non-object entry")
        u = entry.get("uuid")
        n = entry.get("name")
        if not isinstance(u, str) or not uuid_re.match(u):
            sys.exit(f"refusing {src}: invalid uuid")
        if not isinstance(n, str):
            sys.exit(f"refusing {src}: invalid name")
        cleaned.append({"uuid": u, "name": n})

    tmp_fd, tmp_path = tempfile.mkstemp(prefix=".whitelist.", dir=dst_dir)
    try:
        with os.fdopen(tmp_fd, "w", encoding="utf-8") as out:
            json.dump(cleaned, out, separators=(",", ":"))
            out.write("\n")
        os.chmod(tmp_path, 0o644)
        os.replace(tmp_path, dst)
    except BaseException:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise
  '';

  proxyAllowedHosts = [
    "api.curseforge.com"
    "*.forgecdn.net"
    "maven.neoforged.net"
    "api.modrinth.com"
    "cdn.modrinth.com"
    "raw.githubusercontent.com"
    "v.kubejs.com"
    "code.redspace.io"
    "adastra.terrarium.earth"
    "discord.com"
    "*.discord.gg"
    "*.discordapp.com"
    "*.discordapp.net"
    "*.mojang.com"
    "libraries.minecraft.net"
    "api.minecraftservices.com"
    "playerdb.co"
    "repo1.maven.org"
    "*.lucko.me"
  ];

  # Modrinth version IDs, pinned: bumps are deliberate (world backup + join test).
  serverExtras = [
    "vDyrHl8l:qiZ49HIW"
    "fALzjamp:LuFhm4eU"
    "OnlVIpq5:9vSFkDAr"
    "SvXrP8rT:bgOuoTrA"
    "wdZidyDu:otBu1NwO"
    "COlSi5iR:VACgDPOc"
    "gvQqBUqZ:DDUrRVCA"
    "JkxWVYwU:SUeOFygw"
    "4WWQxlQP:6N9hXiRa"
  ];

  sableLagFixJar = pkgs.fetchurl {
    name = "sablelagfix-1.0.1.jar";
    url = "https://mediafilez.forgecdn.net/files/10360/851/sablelagfix-1.0.1.jar";
    sha256 = "57e93caf44755bf18d1238346d353edfb6be1759c1b3ec66618a7b080bec8377";
  };

  # Fixes pasta low_rtt_dst window-clamping silent-drop bug (5e7a154) and fast-retransmit storm (2ac075a62864).
  passtLatest = pkgs.passt.overrideAttrs (_: rec {
    version = "2026_12_04.a39d958";
    src = pkgs.fetchurl {
      url = "https://passt.top/passt/snapshot/passt-${version}.tar.gz";
      hash = "sha256-Pf0lI0TXGVvZJOsClZ3wAvbmQ0xLIQpvQ7kzDL7Bh8c=";
    };
    makeFlags = [
      "prefix=${placeholder "out"}"
      "VERSION=${version}"
    ];
  });

  manualDownloads = [
    {
      name = "create-aeronautics-bundled-1.21.1-1.3.2.jar";
      url = "https://cdn.modrinth.com/data/oWaK0Q19/versions/44pLdPGg/create-aeronautics-bundled-1.21.1-1.3.2.jar";
      sha256 = "a3f330d4757640f8715d991a43eedb826e4d0e51558d859c843ae6693bd35f1e";
    }
    {
      name = "cobblenav-neoforge-2.4.2.jar";
      url = "https://cdn.modrinth.com/data/bI8Nt3uA/versions/uDp2V5cU/cobblenav-neoforge-2.4.2.jar";
      sha256 = "7ba8ad4ff7f0dd30dd353f5179dec103491906fbdb6555ca1b3d84eaa92d2126";
    }
    {
      name = "imfast-NEOFORGE-1.21.1-1.0.3.jar";
      url = "https://cdn.modrinth.com/data/PaUMOeP0/versions/FWI4gJ6y/imfast-NEOFORGE-1.21.1-1.0.3.jar";
      sha256 = "59bef0451a2045cc357b601fb1ff88da60e761867b1fd6eeaff63fa215b51c8b";
    }
    {
      name = "simulatedcoasters-0.1.5.jar";
      url = "https://cdn.modrinth.com/data/W1ZUfWdr/versions/PGhQoSBq/simulatedcoasters-0.1.5.jar";
      sha256 = "f80b4c3cdf9fa6188804967147761b0373e150a6eadbdc53626e5ac9700b2049";
    }
    {
      name = "Structory_26.2_v1.3.7.jar";
      url = "https://cdn.modrinth.com/data/aKCwCJlY/versions/TUbwu7eG/Structory_26.2_v1.3.7.jar";
      sha256 = "e9079b2bb9bc2efb9b0f1244376488e41f8b50f25415094d8f03dc753cdfb131";
    }
    {
      name = "Structory_Towers_26.1_v1.0.16.jar";
      url = "https://cdn.modrinth.com/data/j3FONRYr/versions/ioKwCTuD/Structory_Towers_26.1_v1.0.16.jar";
      sha256 = "a9c1715219642c87d105bd944a0316c9a22cd3caf83836e21bcaaee3fd4f04e2";
    }
    {
      name = "zamega-neoforge-1.8.2+1.8.2.jar";
      url = "https://cdn.modrinth.com/data/2V1Y86sc/versions/vqbkMrnN/zamega-neoforge-1.8.2%2B1.8.2.jar";
      sha256 = "f3a572ca4057dbacc1933fdc9e0cdce40543d5b9b299613891cd3d4bebd2ff88";
    }
    {
      name = "SSRD-2.1.1-beta-1.21.1.jar";
      url = "https://cdn.modrinth.com/data/fJ183v3D/versions/1yrCelAs/SSRD-2.1.1-beta-1.21.1.jar";
      sha256 = "18fb76315fa068075086ff529ca59a20fba5ef7d4c151ad724e7c8c0c6b4cdef";
    }
    {
      name = "cobblemon-expeditions-neoforge-1.8.3.jar";
      url = "https://cdn.modrinth.com/data/HtRy1shF/versions/bSu8UbvT/cobblemon-expeditions-neoforge-1.8.3.jar";
      sha256 = "89059dbbd0b596cb90d4331a388a140677d5d8522cb9f36dfb6de26b3544b651";
    }
    {
      name = "cataclysm_spellbooks-1.1.15-1.21.jar";
      url = "https://cdn.modrinth.com/data/3FEg0A8D/versions/7fmcTGwb/cataclysm_spellbooks-1.1.15-1.21.jar";
      sha256 = "46e66d47204a5e4d68e146b23920255d6958a22b10371f7365716b427c75d290";
    }
    {
      name = "extrahnn-1.21.1-2.2.5-NeoForge.jar";
      url = "https://mediafilez.forgecdn.net/files/8531/861/extrahnn-1.21.1-2.2.5-NeoForge.jar";
      sha256 = "e2c2f31a3a39b9e155cc89f562d768c4b071dd2b5c709ba71ee9ebff92bc44cd";
    }
  ];

  downloadsRepo = pkgs.runCommand "atm10ultimate-cf-downloads" { } (
    ''
      mkdir -p $out/mods
    ''
    + lib.concatMapStrings (d: ''
      cp ${
        pkgs.fetchurl {
          inherit (d) url sha256;
          name = lib.replaceStrings [ "+" ] [ "-" ] d.name;
        }
      } "$out/mods/${d.name}"
    '') manualDownloads
  );

  pregenCommand = null;

  crashWatchdog = pkgs.writeShellApplication {
    name = "atm10ultimate-crash-watchdog";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.systemd
      pkgs.mcrcon
    ];
    text = ''
      unit=atm10ultimate.service
      [ "$(systemctl is-active "$unit")" = active ] || exit 0
      started=$(date -d "$(systemctl show "$unit" -p ActiveEnterTimestamp --value)" +%s)
      crash=$(find ${dataDir}/crash-reports -maxdepth 1 -name 'crash-*-server.txt' -newermt "@$started" -print -quit 2>/dev/null || true)
      [ -n "$crash" ] || exit 0
      echo "crash report $crash is newer than the server start; restarting $unit"
      systemctl restart "$unit"
      ${lib.optionalString (pregenCommand != null) ''
        MCRCON_PASS=$(cat ${config.sops.secrets.rcon_password.path})
        export MCRCON_PASS
        for _ in $(seq 1 60); do
          if mcrcon -H 127.0.0.1 -P ${toString rconPort} "list" > /dev/null 2>&1; then
            sleep 30
            mcrcon -H 127.0.0.1 -P ${toString rconPort} "dh config generation.plan SURFACE_THEN_CHUNKS" "${pregenCommand}"
            exit 0
          fi
          sleep 15
        done
        echo "RCON did not come up after the restart; pregen not resumed"
        exit 1
      ''}
    '';
  };

  dailyRestart = pkgs.writeShellApplication {
    name = "atm10ultimate-daily-restart";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
      pkgs.mcrcon
    ];
    text = ''
      unit=atm10ultimate.service
      [ "$(systemctl is-active "$unit")" = active ] || exit 0
      MCRCON_PASS=$(< "$CREDENTIALS_DIRECTORY/rcon_password")
      export MCRCON_PASS
      announce() {
        mcrcon -H 127.0.0.1 -P ${toString rconPort} "tellraw @a {\"text\":\"$1\"}" >/dev/null || true
      }
      announce "Server restarting in 5 minutes."
      sleep 240
      [ "$(systemctl is-active "$unit")" = active ] || exit 0
      announce "Server restarting in 1 minute."
      sleep 55
      [ "$(systemctl is-active "$unit")" = active ] || exit 0
      announce "Server restarting in 5..."
      sleep 1
      for n in 4 3 2 1; do
        announce "$n..."
        sleep 1
      done
      mcrcon -H 127.0.0.1 -P ${toString rconPort} "save-all flush" >/dev/null || true
      systemctl restart "$unit"
    '';
  };

  packFetch = pkgs.writeShellApplication {
    name = "atm10ultimate-pack-fetch";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.findutils
    ];
    text = ''
      dest=${packDir}/${atm10.clientZip}
      if [ -f "$dest" ] && echo "${atm10.clientZipSha256}  $dest" | sha256sum -c --status; then
        exit 0
      fi
      tmp=$(mktemp -p ${packDir} .download.XXXXXX)
      trap 'rm -f "$tmp"' EXIT
      curl -fsSL --retry 5 --retry-all-errors -H @"$CREDENTIALS_DIRECTORY/header" -o "$tmp" \
        "https://git.minz1.com/${atm10.repo}/releases/download/${atm10.tag}/${atm10.clientZip}"
      echo "${atm10.clientZipSha256}  $tmp" | sha256sum -c --status
      chmod 0644 "$tmp"
      mv "$tmp" "$dest"
      find ${packDir} -maxdepth 1 -name '*.zip' ! -name '${atm10.clientZip}' -delete
    '';
  };
in
{
  imports = [
    ../../modules/nixos/rootless-podman.nix
  ];

  system.stateVersion = "25.11";

  homelab.internalCa.consumers = [ "minecraft-whitelist-sync" ];

  # Prevent JVM heap swapping into zram under I/O or page-cache pressure; 12G ZGC heap leaves ~6G headroom in 20G VM.
  zramSwap.enable = lib.mkForce false;
  boot.kernelParams = [ "transparent_hugepage_shmem=advise" ];

  boot.kernel.sysctl = {
    "net.core.default_qdisc" = "fq";
    "net.ipv4.tcp_slow_start_after_idle" = 0;
  };

  networking.firewall.allowedTCPPorts = [
    gamePort
    webhookPort
  ];

  homelab.drift.expectedListeners = [
    {
      address = gameIp;
      port = proxyPort;
    }
    {
      address = gameIp;
      port = topology.services.game-caddy.port;
    }
  ];

  networking.nftables.enable = true;

  networking.nftables.tables.container-egress = {
    family = "inet";
    content = ''
      # Log-only (SEC-17): Discord gateway WSS and authlib (Proxy.NO_PROXY) bypass the proxy; see docs/ops.md.
      chain output {
        type filter hook output priority filter; policy accept;
        meta skuid ${toString config.services.rootless-podman.uid} tcp dport 443 ct state new log prefix "oci-egress-bypass " counter
      }
    '';
  };

  homelab.internalProxy.servers.webhook = {
    address = gameIp;
    port = webhookPort;
    allowedSources = [
      "${authentikIp}/32"
      "${topology.nodes.minz-vultr-nix-1.networks.edge.ip}/32"
      "${topology.nodes.minz-vultr-nix-1.networks.mgmt.ip}/32"
    ];
    upstream = whitelistSyncPort;
    clientAuth = "verify_if_given";
    allowedClientNodes = [ "minz-vultr-nix-1" ];
    routes = [
      {
        match = [ { path = [ "/whitelist.json" ]; } ];
        handle = [
          {
            handler = "subroute";
            routes = [
              (denyUnless { nodes = [ "minz-vultr-nix-1" ]; })
              {
                handle = [
                  {
                    handler = "file_server";
                    root = exportDir;
                  }
                ];
              }
            ];
          }
        ];
        terminal = true;
      }
    ];
  };

  services.caddy = {
    enable = true;
    package = pkgs.caddy.withPlugins pins.caddyBuilds.game;
    settings = {
      logging.logs.default.level = "INFO";
      apps = {
        http.servers.forward_proxy = {
          listen = [ "${gameIp}:${toString proxyPort}" ];
          automatic_https.disable = true;
          logs = { };
          routes = [
            {
              handle = [
                {
                  handler = "forward_proxy";
                  hide_ip = true;
                  hide_via = true;
                  allowed_ports = [ 443 ];
                  acl = [
                    {
                      subjects = proxyAllowedHosts;
                      allow = true;
                    }
                    {
                      subjects = [ "all" ];
                      allow = false;
                    }
                  ];
                }
              ];
            }
          ];
        };
      };
    };
  };

  services.rootless-podman = {
    enable = true;
    user = "oci";
    uid = 902;
  };

  sops.secrets.rcon_password = { };
  sops.secrets.velocity_forwarding_secret = { };
  sops.secrets.discord_bot_token = { };
  sops.secrets.minecraft_authentik_token = { };
  sops.secrets.minecraft_webhook_token.sopsFile = ../../secrets/shared/minecraft.yaml;
  sops.secrets.atm10_download_token.sopsFile = ../../secrets/shared/atm10.yaml;

  sops.templates.mc-env = {
    restartUnits = [
      "atm10ultimate.service"
    ];
    content = ''
      RCON_PASSWORD=${config.sops.placeholder.rcon_password}
    '';
    owner = "oci";
  };

  sops.templates.mc-proxyforge-config = {
    restartUnits = [
      "atm10ultimate.service"
    ];
    content = ''
      [forwarding]
      enabled = true
      mode = "MODERN"
      secret = "${config.sops.placeholder.velocity_forwarding_secret}"
    '';
  };

  sops.templates.mc-discord-config = {
    restartUnits = [
      "atm10ultimate.service"
    ];
    content =
      lib.replaceStrings [ "INSERT BOT TOKEN HERE" ] [ config.sops.placeholder.discord_bot_token ]
        (builtins.readFile ./discordintegration-server.toml);
  };

  sops.templates.atm10-download-header = {
    restartUnits = [
      "atm10ultimate-pack.service"
    ];
    content = "Authorization: token ${config.sops.placeholder.atm10_download_token}";
  };

  sops.templates.whitelist-sync-env = {
    restartUnits = [
      "minecraft-whitelist-sync.service"
    ];
    content = ''
      RCON_HOST=127.0.0.1
      RCON_PORT=${toString rconPort}
      RCON_PASSWORD=${config.sops.placeholder.rcon_password}
      AUTHENTIK_URL=https://${authentikIp}:${toString authentikPort}
      AUTHENTIK_TOKEN=${config.sops.placeholder.minecraft_authentik_token}
      AUTHENTIK_CLIENT_CERT=/var/lib/acme/${hostName}.internal/cert.pem
      AUTHENTIK_CLIENT_KEY=/var/lib/acme/${hostName}.internal/key.pem
      WHITELIST_FILE=${dataDir}/whitelist.json
      WEBHOOK_TOKEN=${config.sops.placeholder.minecraft_webhook_token}
    '';
    owner = "oci";
  };

  systemd.services.atm10ultimate-crash-watchdog = {
    description = "Restart ATM10 Ultimate when a crash leaves the JVM hung";
    after = [ "atm10ultimate.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe crashWatchdog;
      TimeoutStartSec = "30min";
    };
  };

  systemd.timers.atm10ultimate-crash-watchdog = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnActiveSec = "2min";
      OnUnitInactiveSec = "2min";
    };
  };

  systemd.services.atm10ultimate-daily-restart = {
    description = "Announce countdown and restart ATM10 Ultimate daily";
    after = [ "atm10ultimate.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe dailyRestart;
      LoadCredential = [ "rcon_password:${config.sops.secrets.rcon_password.path}" ];
      TimeoutStartSec = "25min";
    };
  };

  systemd.timers.atm10ultimate-daily-restart = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 04:55:00 America/New_York";
      AccuracySec = "1s";
    };
  };

  systemd.services.atm10ultimate-pack = {
    description = "Fetch the pinned ATM10 Ultimate pack zip from Forgejo";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = mkHardened { } // {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = lib.getExe packFetch;
      LoadCredential = [ "header:${config.sops.templates.atm10-download-header.path}" ];
      ProtectSystem = "strict";
      ReadWritePaths = [ packDir ];
    };
  };

  virtualisation.containers.containersConf.settings = {
    engine.helper_binaries_dir = [
      "${passtLatest}/bin"
      "${config.virtualisation.podman.package}/libexec/podman"
    ];
    # Default 65520 jumbo MTU triggers ~15% container-side TCP retransmits on WAN bursts; 1500 aligns with host NIC.
    network.pasta_options = [
      "--mtu"
      "1500"
    ];
  };

  virtualisation.quadlet.containers.atm10ultimate = {
    rootlessConfig.uid = 902;
    containerConfig = {
      # Digest is pinned; image updates require a deliberate change here (world backup + join test).
      inherit (pins.images.minecraftServer) image;
      volumes = [
        "${dataDir}:/data"
        "${packDir}:/pack:ro"
        "${downloadsRepo}:/downloads:ro"
        "${./atm10ultimate-cf-exclude-include.json}:/extras/cf-exclude-include.json:ro"
        "${sableLagFixJar}:/extras/sablelagfix-1.0.1.jar:ro"
      ];
      publishPorts = [
        "${toString gamePort}:${toString gamePort}"
        "${toString rconPort}:${toString rconPort}"
      ];
      environments = {
        EULA = "TRUE";
        MODPACK_PLATFORM = "AUTO_CURSEFORGE";
        CF_SLUG = "atm10-ultimate";
        CF_MODPACK_ZIP = "/pack/${atm10.clientZip}";
        CF_EXCLUDE_INCLUDE_FILE = "/extras/cf-exclude-include.json";
        CF_FORCE_SYNCHRONIZE = "TRUE";
        CF_DOWNLOADS_REPO = "/downloads";
        MODRINTH_PROJECTS = lib.concatStringsSep "," serverExtras;
        MODS = "/extras/sablelagfix-1.0.1.jar";
        # Velocity handles Mojang auth; proxy-compatible-forge rejects logins without the forwarding secret.
        ONLINE_MODE = "FALSE";
        ENABLE_WHITELIST = "TRUE";
        OPS = "minz1";
        ENABLE_RCON = "TRUE";
        RCON_PORT = toString rconPort;
        MOTD = atm10.name;
        DIFFICULTY = "normal";
        MEMORY = "12G";
        MAX_PLAYERS = "10";
        ALLOW_FLIGHT = "TRUE";
        SIMULATION_DISTANCE = "6";
        SYNC_CHUNK_WRITES = "FALSE";
        ENTITY_BROADCAST_RANGE_PERCENTAGE = "80";
        MAX_TICK_TIME = "-1";
        # Velocity requires -1 on backend servers (handles client-side compression itself; modded config packets exceed compressed frame limits).
        NETWORK_COMPRESSION_THRESHOLD = "-1";
        PROXY = "host.containers.internal:${toString proxyPort}";
        PROXY_NON_PROXY_HOSTS = "localhost|127.*|10.*|169.254.*";
        MC_IMAGE_HELPER_OPTS = "-Dhttps.proxyHost=host.containers.internal -Dhttps.proxyPort=${toString proxyPort}";
        JVM_XX_OPTS = "-XX:+UseZGC -XX:+ZGenerational -XX:+AlwaysPreTouch -XX:+DisableExplicitGC -XX:+PerfDisableSharedMem -XX:+UseTransparentHugePages";
        JVM_OPTS = "-Dhttp.proxyHost=host.containers.internal -Dhttp.proxyPort=${toString proxyPort} -Dhttps.proxyHost=host.containers.internal -Dhttps.proxyPort=${toString proxyPort}";
      };
      environmentFiles = [ config.sops.templates.mc-env.path ];
      # itzg healthcheck fires during modpack download causing false failures.
      podmanArgs = [ "--no-healthcheck" ];
      stopTimeout = 60;
    };
    serviceConfig = {
      # + runs as root; the JVM's UID must own config/ or mods can't write their configs.
      ExecStartPre = [
        "+${pkgs.coreutils}/bin/install -d -o ${toString minecraftJvmUid} -g ${toString minecraftJvmUid} -m 750 ${dataDir}/config"
        "+${pkgs.coreutils}/bin/install -o ${toString minecraftJvmUid} -g ${toString minecraftJvmUid} -m 600 ${config.sops.templates.mc-proxyforge-config.path} ${dataDir}/config/proxy-compatible-forge.toml"
        "+${pkgs.coreutils}/bin/install -o ${toString minecraftJvmUid} -g ${toString minecraftJvmUid} -m 600 ${config.sops.templates.mc-discord-config.path} ${dataDir}/config/discordintegration-server.toml"
      ];
      RestartSec = "30s";
      TimeoutStartSec = "15min";
      TimeoutStopSec = "90s";
    };
    unitConfig = {
      After = [
        "caddy.service"
        "atm10ultimate-pack.service"
      ];
      Wants = [ "caddy.service" ];
      Requires = [ "atm10ultimate-pack.service" ];
    };
  };

  services.minecraft-whitelist-sync = {
    enable = true;
    listenAddr = "127.0.0.1:${toString whitelistSyncPort}";
    environmentFile = config.sops.templates.whitelist-sync-env.path;
    extraServiceConfig = mkHardened { privateUsers = false; } // {
      User = "oci";
      Group = "oci";
      SupplementaryGroups = [ "caddy" ];
    };
  };

  systemd.services.minecraft-whitelist-sync = {
    after = [ "acme-${hostName}.internal.service" ];
    wants = [ "acme-${hostName}.internal.service" ];
  };

  security.acme.certs."${hostName}.internal".reloadServices = [ "minecraft-whitelist-sync.service" ];

  systemd.tmpfiles.rules = [
    "d ${packDir} 0755 root root -"
    # ACLs, not chown: itzg's entrypoint reclaims /data's ownership on every container start
    "d ${dataDir} 0750 oci oci -"
    "a+ ${dataDir} - - - - user:oci:rwx,user:${toString minecraftJvmUid}:rx,mask::rwx,default:user:oci:rw-,default:mask::rw-"
    # owned by the writer (oci): a root-owned file under an oci-owned dir is an "unsafe path transition" tmpfiles refuses
    "f ${dataDir}/whitelist.json 0640 oci oci - []"
    # named oci entry: itzg chowns the file to the JVM on start, so ownership alone doesn't keep the sync's write access
    "a+ ${dataDir}/whitelist.json - - - - user:oci:rw-,user:${toString minecraftJvmUid}:r--,mask::rw-"
    # ZGC allocates heap via memfd/shmem; shmem_enabled=advise lets -XX:+UseTransparentHugePages allocate 2MB hugepages
    "w /sys/kernel/mm/transparent_hugepage/shmem_enabled - - - - advise"
    "d ${exportDir} 0755 oci oci -"
  ];

  systemd.services.whitelist-export = {
    description = "Publish the Minecraft whitelist read-only for the edge";
    wantedBy = [ "multi-user.target" ];
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig =
      mkHardened {
        umask = "0022";
        privateUsers = false;
      }
      // {
        Type = "oneshot";
        User = "oci";
        Group = "oci";
        ProtectSystem = "strict";
        ReadWritePaths = [ exportDir ];
        ExecStart = lib.getExe whitelistExport;
      };
  };

  systemd.paths.whitelist-export = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathChanged = "${dataDir}/whitelist.json";
  };

  # Excludes are re-downloadable on start (CurseForge, Modrinth, NeoForge, the pinned pack zip).
  homelab.backups.targets.atm10ultimate-world = {
    paths = [ dataDir ];
    exclude = [
      "${dataDir}/mods"
      "${dataDir}/libraries"
      "${dataDir}/kubejs"
      "${dataDir}/simplebackups"
      "${dataDir}/.cache"
    ];
    # Pause autosave and flush so restic reads a consistent world; a stopped server isn't writing, so
    # an unreachable RCON just means back up as-is. Cleanup runs even if the backup fails.
    prepareCommand = ''
      MCRCON_PASS=$(cat ${config.sops.secrets.rcon_password.path}) \
        ${pkgs.mcrcon}/bin/mcrcon -H 127.0.0.1 -P ${toString rconPort} "save-off" "save-all flush" \
        || echo "RCON unreachable; backing up without pausing saves"
    '';
    cleanupCommand = ''
      MCRCON_PASS=$(cat ${config.sops.secrets.rcon_password.path}) \
        ${pkgs.mcrcon}/bin/mcrcon -H 127.0.0.1 -P ${toString rconPort} "save-on" || true
    '';
    timerConfig = {
      OnCalendar = "*-*-* 01:30:00";
      RandomizedDelaySec = "30m";
      Persistent = true;
    };
  };

  environment.persistence."/persist".directories = [
    # Avoids re-pulling itzg/minecraft-server on every reboot.
    {
      directory = "/var/lib/oci";
      user = "oci";
      group = "oci";
      mode = "0700";
    }
  ];
}
