{ config, lib, ... }:
let
  datasets = lib.concatMap (pool: lib.attrValues pool.datasets) (
    lib.attrValues (config.disko.devices.zpool or { })
  );
  partitions = lib.concatLists (
    lib.mapAttrsToList (
      diskName: disk:
      lib.mapAttrsToList (partName: part: {
        name = "${diskName}.${partName}";
        size = part.size or null;
      }) (if builtins.isAttrs (disk.content or null) then disk.content.partitions or { } else { })
    ) (config.disko.devices.disk or { })
  );
  racing = map (d: d.name) (
    lib.filter (
      d: d.type == "zfs_fs" && d.mountpoint != null && d.options.canmount or null != "noauto"
    ) datasets
  );
  binarySized = map (x: x.name) (
    lib.filter (x: lib.hasSuffix "iB" (toString (x.size or null))) (datasets ++ partitions)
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
