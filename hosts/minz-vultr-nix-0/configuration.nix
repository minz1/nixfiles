{
  config,
  pkgs,
  node,
  topology,
  mkHardened,
  ...
}:

let
  wgAddr = node.networks.mgmt.ip;
  rustfsPort = toString topology.services.rustfs.port;
in
{
  imports = [
    ./hardware-configuration.nix
  ];

  system.stateVersion = "23.11";

  systemd.network.networks."20-enp1s0" = {
    matchConfig.Name = "enp1s0";
    networkConfig.DHCP = "ipv4";
    linkConfig.RequiredForOnline = "routable";
  };

  services.openssh.listenAddresses = [
    {
      addr = wgAddr;
      port = 22;
    }
  ];

  sops.templates.rustfs-env = {
    content = ''
      RUSTFS_ACCESS_KEY=${config.sops.placeholder.rustfs-access-key}
      RUSTFS_SECRET_KEY=${config.sops.placeholder.rustfs-secret-key}
    '';
    owner = config.services.rustfs.user;
    group = config.services.rustfs.group;
  };

  sops.secrets.rustfs-access-key = {
    restartUnits = [ "rustfs.service" ];
  };
  sops.secrets.rustfs-secret-key = {
    restartUnits = [ "rustfs.service" ];
  };

  # rclone-conf, not the `rcloneConfig` option — that renders world-readable in the store.
  sops.secrets.b2-key-id = { };
  sops.secrets.b2-application-key = { };

  sops.templates.rclone-conf = {
    content = ''
      [rustfs]
      type = s3
      provider = Other
      env_auth = false
      access_key_id = ${config.sops.placeholder.rustfs-access-key}
      secret_access_key = ${config.sops.placeholder.rustfs-secret-key}
      endpoint = http://127.0.0.1:${rustfsPort}
      region = us-east-1

      [b2]
      type = b2
      account = ${config.sops.placeholder.b2-key-id}
      key = ${config.sops.placeholder.b2-application-key}
    '';
  };

  swapDevices = [
    {
      device = "/persist/swapfile";
      size = 4096;
    }
  ];

  disko.devices.disk.rustfs = {
    device = node.storage.rustfs_disk;
    content = {
      type = "gpt";
      partitions.data = {
        size = "100%";
        content = {
          type = "filesystem";
          format = "ext4";
          mountpoint = "/var/lib/rustfs";
        };
      };
    };
  };

  services.rustfs = {
    enable = true;
    environmentFile = config.sops.templates.rustfs-env.path;
    settings = {
      RUSTFS_VOLUMES = "/var/lib/rustfs";
      RUSTFS_ADDRESS = ":${rustfsPort}";
      RUSTFS_CONSOLE_ENABLE = "true";
      RUSTFS_CONSOLE_ADDRESS = "127.0.0.1:9001";
      RUSTFS_LOG_LEVEL = "info";
    };
  };

  networking.nftables.enable = true;
  networking.nftables.tables.wg-dev-isolation = {
    family = "inet";
    content = ''
      chain input {
        type filter hook input priority filter - 10; policy accept;
        iifname "${topology.networks.dev.interface}" drop
      }
      chain forward {
        type filter hook forward priority filter - 10; policy accept;
        iifname "${topology.networks.dev.interface}" oifname "${topology.networks.dev.interface}" accept
        iifname "${topology.networks.dev.interface}" drop
        oifname "${topology.networks.dev.interface}" drop
      }
    '';
  };
  homelab.wireguard.fleetTCPPorts = [
    topology.services.rustfs.port
  ];

  systemd.services.rustfs-bucket-setup = {
    description = "Ensure RustFS buckets exist";
    after = [ "rustfs.service" ];
    requires = [ "rustfs.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    environment = {
      AWS_DEFAULT_REGION = "us-east-1";
      AWS_ENDPOINT_URL = "http://127.0.0.1:${rustfsPort}";
    };
    script = ''
      source ${config.sops.templates.rustfs-env.path}
      export AWS_ACCESS_KEY_ID="$RUSTFS_ACCESS_KEY"
      export AWS_SECRET_ACCESS_KEY="$RUSTFS_SECRET_KEY"

      aws=${pkgs.awscli2}/bin/aws

      for i in $(seq 30); do
        $aws s3api list-buckets &>/dev/null && break
        sleep 2
      done

      $aws s3api head-bucket --bucket tofu-state 2>/dev/null \
        || $aws s3api create-bucket --bucket tofu-state

      $aws s3api head-bucket --bucket incus-images 2>/dev/null \
        || $aws s3api create-bucket --bucket incus-images
    '';
  };

  # rclone (not restic copy, which would need every host's repo password); no hard-delete.
  systemd.services.b2-mirror = {
    description = "Mirror RustFS backups + Tofu state buckets to Backblaze B2";
    after = [ "rustfs.service" ];
    path = [ pkgs.rclone ];
    serviceConfig = mkHardened { };
    environment.RCLONE_CONFIG = config.sops.templates.rclone-conf.path;
    # each sync attempted independently — one failing (e.g. the known B2 storage-cap issue,
    # see docs/ops.md) must not silently prevent the other from running, but the service
    # still exits non-zero overall so a real failure keeps surfacing.
    script = ''
      status=0
      rclone sync rustfs:backups b2:minz-homelab-backups --exclude "/tofu-state/**" --checkers 8 --transfers 4 || status=1
      rclone sync rustfs:tofu-state b2:minz-homelab-backups/tofu-state --checkers 8 --transfers 4 || status=1
      exit "$status"
    '';
  };

  # after the fleet's last restic window (media-0, 06:00 America/New_York + 30m)
  systemd.timers.b2-mirror = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 13:00:00";
      RandomizedDelaySec = "30m";
      Persistent = true;
    };
  };
}
