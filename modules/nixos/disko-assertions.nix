{ config, lib, ... }:
let
  datasets = lib.concatMap (pool: lib.attrValues pool.datasets) (
    lib.attrValues config.disko.devices.zpool
  );
  racing = map (d: d.name) (
    lib.filter (
      d: d.type == "zfs_fs" && d.mountpoint != null && d.options.canmount or null != "noauto"
    ) datasets
  );
  binarySized = map (d: d.name) (
    lib.filter (d: lib.hasSuffix "iB" (toString (d.size or null))) datasets
  );
in
{
  assertions = [
    {
      assertion = racing == [ ];
      message = "disko: zfs_fs ${lib.concatStringsSep ", " racing} has a mountpoint without options.canmount = \"noauto\", so zfs-mount races fstab and boot drops to emergency mode.";
    }
    {
      assertion = binarySized == [ ];
      message = "disko: ${lib.concatStringsSep ", " binarySized} is sized in GiB/MiB; disko sizes are written like \"30G\" or \"100M\".";
    }
  ];
}
