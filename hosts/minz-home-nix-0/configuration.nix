{
  config,
  pkgs,
  lib,
  hostName,
  topology,
  fleet,
  node,
  ...
}:

let
  incusNetwork = topology.networks.incus_bridge;
  incusNodeNetwork = node.networks.incus_bridge;
  wgAddr = node.networks.mgmt.ip;
  incusApiPort = 8443;
  incusPrefix = lib.last (lib.splitString "/" incusNetwork.subnet);
  incusClientCert = ../../secrets/incus-client.crt;
  lanNetwork = topology.networks.home_lan;
  lanAddr = node.networks.home_lan.ip;
  lanWaitOnline = "systemd-networkd-wait-online@${lanNetwork.interface}.service";

  # fed by stunnel client mode on the router
  routerSyslogPort = 1514; # unprivileged; DynamicUser Alloy lacks CAP_NET_BIND_SERVICE
  certDir = "/var/lib/acme/${hostName}.internal";
  routerIp = "192.168.0.1";
  zfsDirtyDataMax = "536870912";
  textfileDir = "/run/prometheus-node-exporter-textfile";
  smartMetrics = pkgs.writeShellApplication {
    name = "smart-metrics";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.smartmontools
    ];
    runtimeEnv = {
      SMART_DEVICES = "${node.storage.disk} ${node.storage.incus_disk}";
      TEXTFILE_DIR = textfileDir;
    };
    text = builtins.readFile ../../scripts/smart-metrics.sh;
  };
  sanoidOverrides = {
    minz-attic-0 = {
      hourly = 0;
      daily = 0;
      autosnap = false;
      autoprune = true;
    };
    minz-obs-0 = {
      hourly = 6;
      daily = 2;
    };
    minz-unifi-0 = {
      hourly = 12;
      daily = 3;
    };
    minz-game-0.hourly = 6;
  };
  mgmtIp = name: topology.nodes.${name}.networks.mgmt.ip;
  guestEndpoint =
    service:
    let
      s = topology.services.${service};
    in
    "${topology.nodes.${s.host}.networks.incus_bridge.ip} . ${toString s.port}";
  vpsNames = lib.attrNames (lib.filterAttrs (_: n: n.kind == "vps") topology.nodes);
  fleetClientServices = [
    "step-ca"
    "loki"
    "attic"
    "authentik-oidc"
  ];
  edgeProxiedServices = [
    "authentik"
    "grafana"
    "metrics-write"
    "media-caddy"
    "services-caddy"
    "git"
    "git-ssh"
    "minecraft"
  ];
  vpsForwardAccept =
    name:
    let
      allowed =
        fleetClientServices ++ lib.optionals (topology.nodes.${name}.networks ? edge) edgeProxiedServices;
    in
    "ip saddr ${mgmtIp name} ip daddr . tcp dport { ${
      lib.concatMapStringsSep ", " guestEndpoint allowed
    } } accept";
  deviceForwardAccept =
    d:
    lib.optionalString (d.endpoints != [ ])
      "ip saddr ${d.ip} ip daddr . tcp dport { ${
        lib.concatMapStringsSep ", " (e: "${e.ip} . ${toString e.port}") d.endpoints
      } } accept";
in
{
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/secureboot.nix
    ./desktop-link.nix
    ./decypharr-cache.nix
  ];

  system.stateVersion = "25.11";

  homelab.opkssh.enable = false;

  # Bare-metal EFI — canTouchEfiVariables is required for lanzaboote key enrollment.
  boot.loader.efi.canTouchEfiVariables = true;
  boot.kernelPackages = pkgs.linuxPackages;
  boot.supportedFilesystems = {
    nfs = true;
    zfs = true;
  };
  networking.hostId = "89cfdf56"; # unique per host, required by ZFS
  boot.initrd.kernelModules = [
    "vfio_pci"
    "vfio"
    "vfio_iommu_type1"
  ];
  boot.extraModprobeConfig = ''
    options zfs zfs_arc_max=2147483648 zfs_dirty_data_max=${zfsDirtyDataMax}
    softdep i915 pre: vfio-pci
    softdep xe pre: vfio-pci
  '';
  services.zfs.autoScrub = {
    enable = true;
    interval = "monthly";
  };
  services.zfs.trim = {
    enable = true;
    interval = "weekly";
  };
  services.smartd = {
    enable = true;
    autodetect = true;
    defaults.autodetected = "-a -W 4,50,60";
    notifications.wall.enable = false;
  };
  systemd.tmpfiles.rules = [
    "w /sys/module/zfs/parameters/zfs_dirty_data_max - - - - ${zfsDirtyDataMax}"
  ];
  systemd.services.smart-metrics = {
    description = "Export SMART health to the node exporter textfile collector";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe smartMetrics;
      CapabilityBoundingSet = [
        "CAP_SYS_RAWIO"
        "CAP_SYS_ADMIN"
      ];
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ReadWritePaths = [ textfileDir ];
      TimeoutStartSec = "2min";
    };
  };
  systemd.timers.smart-metrics = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "15min";
    };
  };
  services.sanoid = {
    enable = true;
    datasets = lib.mapAttrs' (
      name: _:
      lib.nameValuePair "incus/pool/custom/default_${name}-persist" (
        {
          hourly = 24;
          daily = 7;
          monthly = 0;
        }
        // (sanoidOverrides.${name} or { })
      )
    ) (lib.filterAttrs (name: n: n.kind == "incus-vm" && name != "minz-runner-0") topology.nodes);
  };
  systemd.services.sanoid.serviceConfig = {
    Type = "oneshot";
    TimeoutStartSec = "30min";
    ExecStartPost = "${config.services.sanoid.package}/bin/sanoid --monitor-snapshots --configdir /etc/sanoid";
  };
  boot.zfs.forceImportRoot = false; # no ZFS root pool here (tmpfs+ext4)

  boot.kernel.sysctl = {
    "net.core.default_qdisc" = "fq";
    "net.ipv4.tcp_slow_start_after_idle" = 0;
  };

  # i915 for stability on Small BAR hardware; enable_guc=3 required for Arc DG2 scheduling.
  boot.kernelParams = [
    "intel_iommu=on"
    "iommu=pt"
    "vfio-pci.ids=8086:9bc5"
    "i915.enable_guc=3"
  ];

  # Without AppArmor, Incus confinement profiles are generated but not enforced.
  security.apparmor.enable = true;

  services.resolved.settings.Resolve.DNS = [
    "9.9.9.9"
    "149.112.112.112"
    "1.1.1.1"
  ];

  networking.nftables.enable = true;
  networking.nftables.tables.wg-incus-audit = {
    family = "inet";
    content = ''
      chain forward {
        type filter hook forward priority filter - 5; policy accept;
        iifname "${topology.networks.mgmt.interface}" oifname "${incusNetwork.interface}" ct state new jump new_from_wg
      }
      chain new_from_wg {
        ip saddr { ${lib.concatMapStringsSep ", " mgmtIp (fleet.withRole "admin-client")} } accept
        ${lib.concatMapStringsSep "\n" vpsForwardAccept vpsNames}
        ${lib.concatMapStringsSep "\n" deviceForwardAccept fleet.restrictedDevices}
        counter
        limit rate 5/second burst 50 packets log prefix "wg0-incus-unlisted "
      }
    '';
  };
  networking.firewall.trustedInterfaces = [ incusNetwork.interface ];
  homelab.wireguard.fleetTCPPorts = [
    22
    incusApiPort
  ];
  homelab.drift.expectedListeners = [
    { port = 111; }
    { port = routerSyslogPort; }
    {
      address = "%${incusNetwork.interface}";
      port = 53;
    }
    {
      protocol = "udp";
      address = "%${incusNetwork.interface}";
      port = 53;
    }
    {
      protocol = "udp";
      address = "%${incusNetwork.interface}";
      port = 67;
    }
    {
      protocol = "udp";
      address = "%${incusNetwork.interface}";
      port = 547;
    }
    {
      protocol = "udp";
      port = 111;
    }
    {
      protocol = "udp";
      port = 123;
    }
  ];
  networking.firewall.interfaces.${lanNetwork.interface}.allowedTCPPorts = [ 22 ];

  systemd.network = {
    netdevs."10-vlan10" = {
      netdevConfig = {
        Name = "vlan10";
        Kind = "vlan";
      };
      vlanConfig.Id = 10;
    };
    networks."20-eno1" = {
      matchConfig.Name = "eno1";
      vlan = [ "vlan10" ];
      address = [ "${lanAddr}/${lib.last (lib.splitString "/" lanNetwork.subnet)}" ];
      dns = [ routerIp ];
      networkConfig.ConfigureWithoutCarrier = true;
    };
    networks."30-vlan10" = {
      matchConfig.Name = "vlan10";
      networkConfig.DHCP = "ipv4";
      linkConfig.RequiredForOnline = "routable";
    };
  };

  services.openssh.openFirewall = false;
  services.openssh.listenAddresses = [
    {
      addr = wgAddr;
      port = 22;
    }
    {
      addr = lanAddr;
      port = 22;
    }
  ];
  systemd.services.sshd = {
    after = [ lanWaitOnline ];
    wants = [ lanWaitOnline ];
  };

  users.users.minz1 = {
    description = "Minz One";
    extraGroups = [
      "incus-admin"
    ];
  };

  programs.neovim = {
    defaultEditor = true;
    viAlias = true;
    vimAlias = true;
  };
  environment.systemPackages = with pkgs; [
    opentofu
    smartmontools
    sops
  ];

  # Real mount, not impermanence — Incus VM volumes survive reboots here.
  disko.devices.disk.incus = {
    device = node.storage.incus_disk;
    content = {
      type = "gpt";
      partitions.data = {
        size = "100%";
        type = "BF00";
        content = {
          type = "zfs";
          pool = "incus";
        };
      };
    };
  };

  disko.devices.zpool.incus = {
    type = "zpool";
    options = {
      ashift = "12";
      autotrim = "off";
    };
    rootFsOptions = {
      compression = "lz4";
      atime = "off";
      xattr = "sa";
      acltype = "posixacl";
      mountpoint = "none";
    };
    datasets = {
      daemon = {
        type = "zfs_fs";
        mountpoint = "/var/lib/incus";
        options.canmount = "noauto";
      };
      pool = {
        type = "zfs_fs";
        options.mountpoint = "none";
      };
    };
  };

  virtualisation.incus = {
    enable = true;
    preseed = {
      config = {
        "core.https_address" = "${wgAddr}:${toString incusApiPort}";
      };
      networks = [
        {
          name = incusNetwork.interface;
          type = "bridge";
          config = {
            "ipv4.address" = "${incusNodeNetwork.ip}/${incusPrefix}";
            "ipv4.nat" = "true";
          };
        }
      ];
      storage_pools = [
        {
          name = "default";
          driver = "zfs";
          config = {
            source = "incus/pool";
          };
        }
      ];
      profiles = [
        {
          name = "default";
          devices = {
            eth0 = {
              name = "eth0";
              network = incusNetwork.interface;
              type = "nic";
            };
            root = {
              path = "/";
              pool = "default";
              size = "20GiB";
              type = "disk";
            };
          };
        }
      ];
    };
  };

  # NTP server for incus-bridge VMs; incusbr0 is trusted so no firewall rule needed.
  services.chrony = {
    enable = true;
    extraConfig = "allow ${incusNetwork.subnet}";
  };

  # Intel I219 (e1000e) hardware unit hang: TSO/GSO stall the tx ring (eno1 dead 3h43m on 2026-11-02).
  # Only the first matching .link applies, so this one must also keep the eno1 name from 99-default.link.
  systemd.network.links."10-eno1" = {
    matchConfig.PermanentMACAddress = "e0:be:03:50:e4:4b";
    linkConfig = {
      Name = "eno1";
      TCPSegmentationOffload = false;
      TCP6SegmentationOffload = false;
      GenericSegmentationOffload = false;
    };
  };

  # syslog_format = rfc3164 is a best guess for the real logread output — no parse errors seen, but confirm live in Grafana Explore.
  environment.etc."alloy/router.alloy".text = ''
    loki.relabel "router" {
      forward_to = []

      rule {
        source_labels = ["__syslog_message_app_name"]
        regex         = "adguard-querylog"
        target_label  = "job"
        replacement   = "adguard-querylog"
      }
    }

    loki.source.syslog "router" {
      listener {
        address       = "0.0.0.0:${toString routerSyslogPort}"
        protocol      = "tcp"
        syslog_format = "rfc3164"
        labels = {
          job = "openwrt-syslog",
        }

        tls_config {
          cert_file = "${certDir}/fullchain.pem"
          key_file  = "${certDir}/key.pem"
        }
      }

      forward_to    = [loki.process.scrub.receiver]
      relabel_rules = loki.relabel.router.rules
    }
  '';

  # nftables-native equivalent of extraCommands — required since this host has networking.nftables.enable = true
  networking.firewall.extraInputRules = ''
    ip saddr ${routerIp} tcp dport ${toString routerSyslogPort} accept
  '';

  # Alloy's syslog listener loads cert_file/key_file once at startup and never re-reads them (Go TLS caching);
  # acme's reloadServices would only SIGHUP it, which isn't reliable here, so force a full restart on renewal.
  security.acme.certs."${hostName}.internal".postRun = "systemctl restart alloy.service";

  systemd.services.incus-add-tofu-cert = {
    description = "Add tofu-automation client certificate to Incus trust store";
    after = [ "incus-preseed.service" ];
    wantedBy = [ "incus.service" ];
    partOf = [ "incus.service" ];
    path = [
      pkgs.incus
      pkgs.openssl
    ];
    # fingerprint-aware so rotating secrets/incus-client.* is just a deploy: stale tofu-automation entries are removed
    restartTriggers = [ incusClientCert ];
    script = ''
      fp=$(openssl x509 -in ${incusClientCert} -noout -fingerprint -sha256 | cut -d= -f2 | tr -d : | tr '[:upper:]' '[:lower:]')
      present=false
      while IFS=, read -r name short; do
        [ "$name" = "tofu-automation" ] || continue
        if [ "$short" = "''${fp:0:12}" ]; then
          present=true
        else
          incus config trust remove "$short"
        fi
      done < <(incus config trust list -f csv | cut -d, -f1,4)
      "$present" || incus config trust add-certificate ${incusClientCert} --name=tofu-automation --type=client
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
  };

}
