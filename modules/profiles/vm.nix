{
  lib,
  modulesPath,
  incusGatewayIp,
  node,
  ...
}:

let
  vmIp = node.networks.incus_bridge.ip;
  nixSize = "${toString node.incus.nix_gib}G";
in
{
  imports = [
    (modulesPath + "/profiles/qemu-guest.nix")
    ../nixos/disko-assertions.nix
  ];

  networking.useNetworkd = true;
  networking.useDHCP = false;

  systemd.network.networks."10-enp" = {
    matchConfig.Name = "en*";
    address = [ "${vmIp}/24" ];
    gateway = [ incusGatewayIp ];
    linkConfig.RequiredForOnline = "routable";
  };

  services.timesyncd.servers = [ incusGatewayIp ];

  services.openssh.listenAddresses = [
    {
      addr = "0.0.0.0";
      port = 22;
    }
  ];

  boot.initrd.availableKernelModules = [
    "ata_piix"
    "uhci_hcd"
    "virtio_pci"
    "virtio_scsi"
    "sd_mod"
    "sr_mod"
  ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = lib.mkDefault false;

  virtualisation.incus.agent.enable = true;

  fileSystems."/" = {
    device = "none";
    fsType = "tmpfs";
    options = [
      "defaults"
      "size=2G"
      "mode=755"
    ];
  };

  fileSystems."/nix".neededForBoot = true;
  fileSystems."/persist".neededForBoot = true;

  disko.devices = {
    disk.root = {
      device = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_incus_root";
      content = {
        type = "gpt";
        partitions = {
          ESP = {
            size = "512M";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [ "umask=0077" ];
            };
          };
        }
        // lib.optionalAttrs (node.incus.swap_gib != null) {
          swap = {
            size = "${toString node.incus.swap_gib}G";
            content = {
              type = "swap";
              discardPolicy = "both";
            };
          };
        };
      };
    };
    disk.persist = {
      device = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_incus_persist";
      content = {
        type = "gpt";
        partitions = {
          nix = {
            size = nixSize;
            content = {
              type = "filesystem";
              format = "ext4";
              mountpoint = "/nix";
            };
          };
          persist = {
            size = "100%";
            content = {
              type = "filesystem";
              format = "ext4";
              mountpoint = "/persist";
              mountOptions = [ "noatime" ];
            };
          };
        };
      };
    };
  };
}
