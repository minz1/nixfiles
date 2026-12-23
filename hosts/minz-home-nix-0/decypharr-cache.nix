{
  lib,
  pkgs,
  utils,
  mkHardened,
  ...
}:

let
  image = "/persist/decypharr-cache.img";
  imageTmp = "/persist/.decypharr-cache.img.tmp";
  mountPoint = "/mnt/decypharr-cache";
  mountUnit = "${utils.escapeSystemdPath mountPoint}.mount";
  containerRootId = "1000000";
  createImage = pkgs.writeShellApplication {
    name = "decypharr-cache-image";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.e2fsprogs
    ];
    text = ''
      skel=$(mktemp -d)
      trap 'rm -rf "$skel" ${imageTmp}' EXIT
      chmod 0755 "$skel"
      mkdir "$skel/data"
      chmod 0755 "$skel/data"
      chown ${containerRootId}:${containerRootId} "$skel/data"
      truncate -s 100G ${imageTmp}
      mkfs.ext4 -F -m 0 -L decypharr-cache -d "$skel" ${imageTmp}
      sync ${imageTmp}
      mv -fT ${imageTmp} ${image}
    '';
  };
in
{
  systemd.services.decypharr-cache-image = {
    description = "Create the ext4 image backing the Decypharr cache";
    before = [
      mountUnit
      "incus.service"
      "shutdown.target"
    ];
    conflicts = [ "shutdown.target" ];
    unitConfig = {
      DefaultDependencies = false;
      ConditionPathExists = "!${image}";
      RequiresMountsFor = "/persist";
    };
    serviceConfig =
      mkHardened {
        umask = "0077";
        capabilityBoundingSet = "CAP_CHOWN";
        privateUsers = false;
        addressFamilies = [ "AF_UNIX" ];
        extraSystemCallFilter = [ "@chown" ];
      }
      // {
        Type = "oneshot";
        ExecStart = lib.getExe createImage;
        PrivateNetwork = true;
        ProtectSystem = "strict";
        ReadWritePaths = [ "/persist" ];
        TimeoutStartSec = "10min";
      };
  };

  fileSystems.${mountPoint} = {
    device = image;
    fsType = "ext4";
    depends = [ "/persist" ];
    noCheck = true;
    options = [
      "loop"
      "nofail"
      "nosuid"
      "nodev"
      "noexec"
      "x-systemd.requires=decypharr-cache-image.service"
      "x-systemd.after=decypharr-cache-image.service"
      "x-systemd.before=incus.service"
    ];
  };
}
