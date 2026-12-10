# Memory for dev-01 (#955): compressed swap in RAM and one host-wide guard.
#
# dev-01 (12 CPUs, 32 GiB, no disk swap) holds about half of its RAM in idle
# harness heaps. Without swap those anonymous pages can never be reclaimed, so
# the only relief for a burst is ending a process: the user-level earlyoom
# guard in modules/home/agent-tools/contract.nix fired 2,357 times in two days.
# zram lets the kernel compress idle heaps instead, and gives the guard's
# second floor (free swap) a meaning, so it acts only when reclaim is exhausted.
#
# Rollback is this one change: `zramSwap.enable = false;`. It also drops the
# sysctl values from the configuration, but neither takes effect live: the
# device is kept across a switch (nixpkgs sets restartIfChanged = false on the
# setup unit) until the next reboot or a manual
# `systemctl stop systemd-zram-setup@zram0`, and systemd-sysctl only writes
# the keys it lists, so the kernel keeps 180/0/0/125 until reboot or until they
# are set back by hand: `sysctl -w vm.swappiness=60 vm.page-cluster=3
# vm.watermark_boost_factor=15000 vm.watermark_scale_factor=10` (the values
# dev-01 had before). Disabling zram alone returns the guard to acting on the
# memory floor alone (no swap makes its swap floor vacuous), which is the
# #955 misfire: roll the guard back with it or lower its floor.

# Activation needs no reboot: zramSwap enables zram-generator, whose unit is
# produced at daemon-reload and pulled in when switch-to-configuration restarts
# the active targets ("including new mounts and swap devices"). Changing the
# size or algorithm later does need a reboot or a manual restart of the unit.
{
  config,
  host,
  lib,
  ...
}:
let
  cfg = config.atyrode.devMemory;
  policy = import ../shared/earlyoom-policy.nix;
in
{
  imports = [
    {
      options.atyrode.devMemory = {
        verificationMemoryHigh = lib.mkOption {
          type = lib.types.str;
          default = "13G";
          description = "MemoryHigh for the shared myParcelle local admission slice, or infinity to disable throttling.";
        };
        verificationMemoryMax = lib.mkOption {
          type = lib.types.str;
          default = "15G";
          description = "MemoryMax for the shared myParcelle local admission slice, or infinity to disable the aggregate cap.";
        };
      };
    }
  ];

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
  boot.kernel.sysctl = lib.mkIf config.zramSwap.enable {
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

  # One host-wide guard, as a root-less system service (the standard NixOS
  # module: DynamicUser holding CAP_KILL and CAP_IPC_LOCK, which signals any process whatever
  # its owner). The per-user guard could stop only alex's processes and looped
  # on refused kills of build users and CI containers (11,415 in six days), so
  # it is off here; wsl and portable profiles keep it. Floors, victim selection
  # and the ignored session anchors are the shared policy, with its reasoning.
  # The upstream unit already runs it at Nice=-20 and OOMScoreAdjust=-100; no
  # notifications, hooks or D-Bus. The report interval is off, as before.
  services.earlyoom = {
    enable = true;
    freeMemThreshold = policy.memoryPercent;
    freeSwapThreshold = policy.swapPercent;
    reportInterval = 0;
    extraArgs = policy.system.args;
  };
  home-manager.users.${host.username} = {
    atyrode.agentTools.resourceGuard = {
      earlyoom.enable = false;
      # Tern shares its cgroup across OMP sessions. This is a ceiling on
      # the app slice, not a per-session limit or a change to the Tern unit.
      memoryHigh = lib.mkDefault "44G";
      memoryMax = lib.mkDefault "50G";
    };

    # myParcelle starts transient scopes under this implicit slice. Each
    # keeps its own admission-time cap and existing runtime CPU properties.
    xdg.configFile."systemd/user/app-myparcelle.slice.d/50-atyrode-memory.conf".text = ''
      [Slice]
      MemoryHigh=${cfg.verificationMemoryHigh}
      MemoryMax=${cfg.verificationMemoryMax}
    '';
  };
}
