{
  config,
  lib,
  pkgs,
  ...
}:

{
  boot = {
    initrd.availableKernelModules = [
      "virtio_pci"
      "virtio_blk"
      "virtio_net"
    ];
    # Disko derives the GRUB install device from the reviewed EF02
    # partition on the by-path target disk; declaring it again here would
    # duplicate mirroredBoots.
    loader.grub.enable = true;
    # The drive can grow under the installed system. The root partition then
    # takes the new room, and its file system follows while it is in use.
    growPartition = true;
  };
  fileSystems."/".autoResize = true;

  # ext4 keeps five percent for root, about 100 GiB on this drive. One percent
  # still lets the system's own services write when everything else is full.
  # It pulls the growth in and waits for it: both write the same header.
  systemd.services.root-reserve =
    let
      growth = [
        "growpart.service"
        "systemd-growfs-root.service"
      ];
    in
    {
      description = "Keep one percent of the root file system for root";
      wantedBy = [ "multi-user.target" ];
      wants = growth;
      after = growth;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${lib.getExe' pkgs.e2fsprogs "tune2fs"} -m 1 ${config.fileSystems."/".device}";
      };
    };
}
