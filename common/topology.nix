{
  networks = {
    mgmt = {
      type = "wireguard";
      subnet = "10.8.0.0/24";
      interface = "wg0";
      listenPort = 51820;
    };
    edge = {
      type = "wireguard";
      subnet = "10.9.0.0/24";
      interface = "wg1";
      listenPort = 51820;
    };
    incus_bridge = {
      type = "incus";
      subnet = "10.10.0.0/24";
      interface = "incusbr0";
    };
    home_lan = {
      type = "lan";
      subnet = "192.168.0.0/24";
      interface = "eno1";
    };
  };

  nodes = {
    minz-vultr-nix-1 = {
      kind = "vps";
      storage = {
        disk = "/dev/vda";
        nix_gib = 20;
      };
      networks = {
        mgmt = {
          ip = "10.8.0.6";
          role = "client";
          publicKey = "DZWgrp45RwS1bjT4NH09VwJCiMsPj9SJ9BYbybOWj3Q=";
        };
        edge = {
          ip = "10.9.0.1";
          role = "server";
          publicKey = "vYiMqAq7yI5BMi/9ukviFFvlPWPjuXBUvr8rac2NHR4=";
          endpoint = "45.32.132.192:51820";
        };
      };
    };

    minz-vultr-nix-0 = {
      kind = "vps";
      storage = {
        disk = "/dev/vda";
        nix_gib = 20;
        rustfs_disk = "/dev/disk/by-id/virtio-ord-0120c5fa42b742";
      };
      networks = {
        mgmt = {
          ip = "10.8.0.1";
          role = "server";
          publicKey = "uZXFD33BmQXlOlM4NuNyONwq8cy0ZkmNzVOtRYGeK0g=";
          endpoint = "144.202.58.162:51820";
        };
      };
    };

    minz-desktop = {
      kind = "device";
      roles = [ "admin-client" ];
      networks.mgmt = {
        ip = "10.8.0.4";
        role = "client";
        publicKey = "2TsSYIS2fQMNCI1cXfRHGYF6F7B8DAw5eMtdbJfQoDA=";
      };
    };

    minz-laptop = {
      kind = "device";
      roles = [ "admin-client" ];
      networks.mgmt = {
        ip = "10.8.0.7";
        role = "client";
        publicKey = "9PPiCWzZGOcdP2PdGkSFTDY2tpp59Cu9+PGRrxZXUDY=";
      };
    };

    minz-iphone = {
      kind = "device";
      allowedServices = [
        "authentik-oidc"
        "services-caddy"
        "broker-ui"
      ];
      allowedEndpoints = [
        {
          host = "minz-desktop";
          port = 3773;
        }
      ];
      networks.mgmt = {
        ip = "10.8.0.8";
        role = "client";
        publicKey = "JPWsbZE3xWUu2gbZm9dhg3yXS/VPum95PcDlUZgjWz4=";
      };
    };

    minz-obs-0 = {
      kind = "incus-vm";
      incus = {
        nix_gib = 30;
        total_gib = 100;
        cpus = 2;
        memory_gib = 2;
      };
      networks.incus_bridge = {
        ip = "10.10.0.2";
      };
    };

    minz-media-0 = {
      kind = "incus-container";
      incus = {
        root_gib = 160;
        cpus = 4;
        memory_gib = 10;
        gpu = "0000:03:00.0";
        nesting = true;
      };
      networks.incus_bridge = {
        ip = "10.10.0.7";
      };
    };

    minz-authentik-0 = {
      kind = "incus-vm";
      roles = [ "control-plane" ];
      incus = {
        nix_gib = 30;
        total_gib = 100;
        cpus = 2;
        memory_gib = 2;
      };
      networks.incus_bridge = {
        ip = "10.10.0.3";
      };
    };

    minz-pki-0 = {
      kind = "incus-vm";
      roles = [ "control-plane" ];
      incus = {
        nix_gib = 10;
        total_gib = 15;
        cpus = 1;
        memory_gib = 1;
      };
      networks.incus_bridge.ip = "10.10.0.8";
    };

    minz-game-0 = {
      kind = "incus-vm";
      incus = {
        nix_gib = 20;
        total_gib = 100;
        cpus = 8;
        memory_gib = 20;
      };
      networks.incus_bridge = {
        ip = "10.10.0.9";
      };
    };

    minz-services-0 = {
      kind = "incus-vm";
      incus = {
        nix_gib = 18;
        total_gib = 40;
        cpus = 2;
        memory_gib = 1;
      };
      networks.incus_bridge = {
        ip = "10.10.0.6";
      };
    };

    minz-attic-0 = {
      kind = "incus-vm";
      roles = [ "control-plane" ];
      incus = {
        nix_gib = 20;
        total_gib = 100;
        cpus = 2;
        memory_gib = 1;
      };
      networks.incus_bridge.ip = "10.10.0.12";
    };

    minz-runner-0 = {
      kind = "incus-vm";
      roles = [ "ci-runner" ];
      incus = {
        nix_gib = 60;
        total_gib = 100;
        cpus = 4;
        memory_gib = 2;
      };
      networks.incus_bridge.ip = "10.10.0.13";
    };

    minz-git-0 = {
      kind = "incus-vm";
      incus = {
        nix_gib = 20;
        total_gib = 40;
        cpus = 2;
        memory_gib = 1;
      };
      networks.incus_bridge.ip = "10.10.0.14";
    };

    minz-unifi-0 = {
      kind = "incus-vm";
      incus = {
        nix_gib = 15;
        total_gib = 35;
        cpus = 2;
        memory_gib = 3;
      };
      networks = {
        incus_bridge.ip = "10.10.0.15";
        home_lan.ip = "192.168.0.6";
      };
    };

    minz-broker-0 = {
      kind = "incus-vm";
      roles = [ "control-plane" ];
      incus = {
        nix_gib = 10;
        total_gib = 15;
        cpus = 1;
        memory_gib = 1;
      };
      networks.incus_bridge.ip = "10.10.0.16";
    };

    minz-home-nix-0 = {
      kind = "incus-host";
      roles = [ "control-plane" ];
      storage = {
        # 256GB NVMe — NixOS system disk
        disk = "/dev/disk/by-id/nvme-SAMSUNG_MZALQ256HAJD-000L1_S4YDNX0R638478";
        nix_gib = 60;
        # 500GB SATA SSD — ZFS pool "incus", backs the Incus storage pool and /var/lib/incus
        incus_disk = "/dev/disk/by-id/ata-WDC_WDBNCE5000PNC_21112L803982";
      };
      # overcommit leans on zram, see docs/roadmap.md HOST-6
      memory = {
        total_gib = 46;
        overcommit = 1.25;
        reserve_gib = 8;
      };
      networks = {
        mgmt = {
          ip = "10.8.0.5";
          role = "client";
          publicKey = "+blk0F4E4MKuA6VKnI69+GihhVuGVqLpDdrhsvyAe2U=";
          extraAllowedIPs = [ "10.10.0.0/24" ];
        };
        edge = {
          ip = "10.9.0.2";
          role = "client";
          publicKey = "0mlUEEBmb79D/ikl/39+/n1wFpIe5AeB90mLhi1Wd1Y=";
          extraAllowedIPs = [ "10.10.0.0/24" ];
        };
        incus_bridge = {
          ip = "10.10.0.1";
          role = "gateway";
        };
        home_lan.ip = "192.168.0.5";
      };
    };
  };
}
