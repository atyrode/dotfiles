# dev-01's root after its drive has grown: activating the configuration gives
# the new room to the partition and to the file system in use, without a
# restart, and a drive enlarged later is taken in by the next start.
{ pkgs, hostConfig }:
let
  host = hostConfig.config;
  root = host.fileSystems."/";

  # A drive laid out as disko laid out dev-01's, at a sixty-fourth of its size,
  # and doubled afterwards: its partition table still ends at the old end, and
  # the file system needs more group descriptors to follow, as it does there.
  drive =
    pkgs.runCommand "grown-drive"
      {
        nativeBuildInputs = [
          pkgs.e2fsprogs
          pkgs.qemu-utils
          pkgs.util-linux
        ];
      }
      ''
        truncate --size 16G drive
        sfdisk --quiet drive << 'EOF'
        label: gpt
        start=2048, size=2048, type=21686148-6449-6E6F-744E-656564454649, name=disk-dev-01-bios
        start=4096, size=33548288, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name=disk-dev-01-root
        EOF
        mkfs.ext4 -q -F -E offset=2097152,lazy_itable_init=1 drive 16381M
        truncate --size 32G drive
        mkdir "$out"
        qemu-img convert -f raw -O qcow2 drive "$out/drive.qcow2"
      '';

  onThatDrive = {
    virtualisation.useDefaultFilesystems = false;
    virtualisation.fileSystems."/" = {
      inherit (root) device fsType;
      options = [ "noatime" ];
    };
  };

  # What dev-01 declares about its root, and nothing else of it.
  declared = {
    boot = { inherit (host.boot) growPartition; };
    virtualisation.fileSystems."/" = { inherit (root) autoResize; };
    systemd.services.root-reserve = {
      inherit (host.systemd.services.root-reserve)
        description
        wantedBy
        wants
        after
        serviceConfig
        ;
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "dev-01-root-growth";
  requiredFeatures.kvm = false;
  nodes = {
    # Runs without it, then activates it.
    switched = {
      imports = [ onThatDrive ];
      specialisation.declared.configuration = declared;
    };
    started.imports = [
      onThatDrive
      declared
    ];
  };
  testScript = ''
    import os
    import shutil
    import subprocess

    GIB = 1024**3


    def root(machine):
        """The size of the file system, and the share of it that only root may fill."""
        blocks, free, available, size = map(int, machine.succeed("stat -f -c '%b %f %a %S' /").split())
        return blocks * size, (free - available) / blocks


    # Both machines start from this drive, one after the other.
    drive = os.path.abspath("drive.qcow2")
    shutil.copyfile("${drive}/drive.qcow2", drive)
    os.environ["NIX_DISK_IMAGE"] = drive

    switched.wait_for_unit("multi-user.target")
    switched.succeed("echo kept > /root/kept")
    size, reserve = root(switched)
    assert size < 16 * GIB, f"{size} bytes before"
    assert reserve > 0.04, f"{reserve:.1%} kept for root before"

    with subtest("activating it grows the root in use, without a restart"):
        boot = switched.succeed("cat /proc/sys/kernel/random/boot_id")
        switched.succeed("/run/current-system/specialisation/declared/bin/switch-to-configuration test >&2")
        switched.wait_for_unit("root-reserve.service")
        size, reserve = root(switched)
        assert size > 30 * GIB, f"{size} bytes after"
        assert 0 < reserve < 0.02, f"{reserve:.1%} kept for root after"
        assert switched.succeed("cat /proc/sys/kernel/random/boot_id") == boot
    switched.shutdown()

    with subtest("a drive enlarged later is taken in by the next start"):
        subprocess.run(["${pkgs.qemu-utils}/bin/qemu-img", "resize", drive, "40G"], check=True)
        started.wait_for_unit("multi-user.target")
        size, reserve = root(started)
        assert size > 38 * GIB, f"{size} bytes after the start"
        assert 0 < reserve < 0.02, f"{reserve:.1%} kept for root after the start"
        started.succeed("grep -x kept /root/kept")

    with subtest("where nothing is left to take, the root stays as it is"):
        started.succeed("systemctl restart growpart.service")
        assert "NOCHANGE" in started.succeed("journalctl --boot --unit growpart.service")
        assert root(started)[0] == size
  '';
}
