# Compressed swap in RAM for dev-01 (#955).
#
# dev-01 (12 CPUs, 32 GiB, no disk swap) holds about half of its RAM in idle
# harness heaps. Without swap those anonymous pages can never be reclaimed, so
# the only relief for a burst is ending a process: the user-level earlyoom
# guard in modules/home/agent-tools/contract.nix fired 2,357 times in two days.
# zram lets the kernel compress idle heaps instead, and gives the guard's
# second floor (free swap) a meaning, so it acts only when reclaim is exhausted.
#
# Rollback is this one change: `zramSwap.enable = false;`. The device is kept
# across a switch (nixpkgs sets restartIfChanged = false on the setup unit), so
# an applied rollback leaves it in place until the next reboot or a manual
# `systemctl stop systemd-zram-setup@zram0`; the sysctl values revert at once.
#
# Activation needs no reboot: zramSwap enables zram-generator, whose unit is
# produced at daemon-reload and pulled in when switch-to-configuration restarts
# the active targets ("including new mounts and swap devices"). Changing the
# size or algorithm later does need a reboot or a manual restart of the unit.
_: {
  zramSwap = {
    enable = true;
    algorithm = "zstd"; # best ratio of the fast algorithms; also the NixOS default
    # Uncompressed capacity: 8 GiB of 32 GiB. At the usual 2-3x ratio for
    # program heaps a full device costs about 3 GiB of RAM; fully incompressible
    # data would cost the whole 8 GiB, which is the ceiling. `zramctl` shows the
    # real ratio once it runs.
    memoryPercent = 25;
  };

  # Values commonly used for swap on zram (Pop!_OS defaults, ArchWiki "zram";
  # the kernel's vm.rst endorses swappiness above 100 for in-memory swap).
  boot.kernel.sysctl = {
    # Relative cost of swapping anonymous pages against dropping file cache,
    # 0-200. Compressing an idle heap is far cheaper than re-reading a file
    # from the virtual disk, so prefer it.
    "vm.swappiness" = 180;
    # Swap read-ahead as a power of two. zram has no seek cost, so read-ahead
    # only decompresses pages nobody asked for: 0 turns it off.
    "vm.page-cluster" = 0;
    # Do not temporarily raise watermarks after fragmentation events; boosting
    # reclaims more than needed, which on zram means extra compression work.
    "vm.watermark_boost_factor" = 0;
    # Start background reclaim earlier (1.25% of RAM between watermarks, kernel
    # default 0.1%) so kswapd works ahead of allocation bursts instead of
    # stalling the allocating process in direct reclaim.
    "vm.watermark_scale_factor" = 125;
  };
}
