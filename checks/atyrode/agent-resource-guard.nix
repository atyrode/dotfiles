{
  lib,
  pkgs,
  nixosConfigs,
}:

let
  fixtures = import ../lib/omp-fixtures.nix { inherit lib pkgs; };
  inherit (fixtures) darwinAgentTools linuxAgentTools;
  linuxSliceDropIn =
    linuxAgentTools.xdg.configFile."systemd/user/app.slice.d/50-atyrode-memory.conf".text;
  linuxEarlyoomService = linuxAgentTools.systemd.user.services.atyrode-earlyoom;
  darwinHasSliceDropIn =
    darwinAgentTools.xdg.configFile ? "systemd/user/app.slice.d/50-atyrode-memory.conf";
  darwinHasEarlyoomService = darwinAgentTools.systemd.user.services ? atyrode-earlyoom;

  # The guard as dev-01 really gets it, and what the host does about swap.
  # zramSwap has a removed option, so it is read field by field, never as a
  # whole. Other hosts must stay as they were (#955 scopes zram to dev-01).
  zramOf = name: nixosConfigs.${name}.config.zramSwap;
  sysctlOf = name: nixosConfigs.${name}.config.boot.kernel.sysctl;
  devZram = zramOf "dev-01";
  devSysctl = sysctlOf "dev-01";
  devConfig = nixosConfigs.dev-01.config;
  userGuardOn =
    name:
    (lib.head (lib.attrValues nixosConfigs.${name}.config.home-manager.users)).systemd.user.services
      ? atyrode-earlyoom;
  # The host-wide guard's argv, rendered by the standard NixOS module; a pure
  # string, so an aarch64-linux evaluation never builds dev-01's x86_64 closure.
  devArgs = pkgs.writeText "dev-01-earlyoom-args" devConfig.systemd.services.earlyoom.environment.EARLYOOM_ARGS;
  zramFields = {
    inherit (devZram) enable;
    inherit (devZram) algorithm;
    inherit (devZram) memoryPercent;
    inherit (devZram) priority;
  };
  swapOf = name: (zramOf name).enable || nixosConfigs.${name}.config.swapDevices != [ ];
  otherHosts = lib.filter (name: name != "dev-01") (lib.attrNames nixosConfigs);
  # The one value the sysctl evaluation must agree on, rendered for the shell.
  expectedSysctl = {
    "vm.swappiness" = 180;
    "vm.page-cluster" = 0;
    "vm.watermark_boost_factor" = 0;
    "vm.watermark_scale_factor" = 125;
  };
in
pkgs.runCommand "check-agent-resource-guard" { } ''
  # Account for the stack on app.slice, but do not impose a hard ceiling.
  # MemoryMax cannot distinguish state-owning harness processes from their
  # recreatable workers; earlyoom below can, so it must see host-wide pressure.
  dropIn=${lib.escapeShellArg linuxSliceDropIn}
  grep -Fqx '[Slice]' <<<"$dropIn"
  grep -Fqx 'MemoryAccounting=yes' <<<"$dropIn"
  grep -Fqx 'MemoryMax=infinity' <<<"$dropIn"

  # MemoryHigh must stay out of the default drop-in. It throttles instead of
  # limiting: the kernel charges reclaim to the allocating thread, which on
  # this workload parked the whole slice in swap thrash - millions of throttle
  # events and tens of minutes of full stall - while never once preventing an
  # OOM. It wedged agent sessions unrecoverably and protected nothing.
  grep -Fq 'MemoryHigh' <<<"$dropIn" && false

  # earlyoom backstops host-wide exhaustion and must stay unprivileged:
  # Nice=/OOMScoreAdjust= are what upstream recommends for its *root* unit,
  # but a user service can set neither and would fail to start. Assert the
  # earlier 15% memory / 20% swap intervention point as part of the policy.
  guard=${lib.escapeShellArg linuxEarlyoomService.Service.ExecStart}
  grep -Fq 'earlyoom' "$guard"
  grep -Fq -- '-m 15' "$guard"
  grep -Fq -- '-s 20' "$guard"
  grep -Fq -- '--prefer' "$guard"
  grep -Fq -- '--avoid' "$guard"

  # The per-user guard (wsl, portable profiles) behaves exactly as it did before
  # #955: score-based selection with --avoid, no --sort-by-rss, no --ignore, no
  # qemu in --prefer. Unprivileged, it cannot stop other users' processes, and
  # size-ordered selection would rank those first, be refused, and retry the
  # same one every second. The rendered argument list is pinned to what main had.
  grep -Fq -- '--sort-by-rss' "$guard" && false
  grep -Fq -- '--ignore' "$guard" && false
  grep -Fq -- 'qemu' "$guard" && false
  userArgs=$(sed -n '/^exec /,$p' "$guard" | tr -d '\\\n' | sed 's|^exec [^ ]*earlyoom ||; s/  */ /g; s/^ //; s/ $//')
  test "$userArgs" = "-m 15 -s 20 -r 0 --avoid '^(sshd|systemd|dbus-daemon|zsh|tmux.*|omp)\$' --prefer '^(bun|node|chrome|chromium|MainThread)\$'"

  # Victim policy is the point of the flags, so evaluate the patterns against
  # real process names rather than grepping their source: the patterns are
  # anchored (^...$) to the whole name, so a substring such as `chrome` does
  # not cover Chromium's `chromium` processes. An `omp` session and the tmux
  # server it lives in own state that cannot be reconstructed - panes,
  # worktrees, conversation history - so both belong on the avoid side and
  # must never drift back into --prefer. What a session spawns is the
  # unbounded, individually recreatable half and stays preferred.
  preferPattern=$(sed -n "s/.*--prefer '\([^']*\)'.*/\1/p" "$guard")
  avoidPattern=$(sed -n "s/.*--avoid '\([^']*\)'.*/\1/p" "$guard")
  test -n "$preferPattern"
  test -n "$avoidPattern"
  for expendable in bun node chrome chromium MainThread; do
    grep -Eq -- "$preferPattern" <<<"$expendable"
  done
  for protected in omp 'tmux: server'; do
    grep -Eq -- "$avoidPattern" <<<"$protected"
    grep -Eq -- "$preferPattern" <<<"$protected" && false
  done
  test ${if linuxEarlyoomService.Service ? Nice then "1" else "0"} = 0
  test ${if linuxEarlyoomService.Service ? OOMScoreAdjust then "1" else "0"} = 0
  test ${lib.escapeShellArg (lib.concatStringsSep " " linuxEarlyoomService.Install.WantedBy)} = 'default.target'

  # dev-01 is where the guard fires on swap that does not exist (#955): it
  # runs the guard above, with a zram device of 25% of RAM and the
  # four swap-on-zram sysctl values. zram-generator (what zramSwap enables)
  # supplies the setup unit and the config that makes the device at activation.
  # One host-wide guard on dev-01: the standard NixOS system service (it
  # signals any owner's process, so nixbld builders and CI containers are
  # reachable), with the user-level one off there and unchanged elsewhere. No
  # notifications or hook, and not a protected service for the disruption
  # preview: stopping the user unit and starting this one is a plain unit change.
  test ${if devConfig.services.earlyoom.enable then "1" else "0"} = 1
  test ${if devConfig.services.earlyoom.enableNotifications then "1" else "0"} = 0
  test ${if devConfig.services.earlyoom.killHook == null then "1" else "0"} = 1
  test ${if userGuardOn "dev-01" then "1" else "0"} = 0
  test ${if userGuardOn "wsl" then "1" else "0"} = 1
  test ${
    if lib.any (name: nixosConfigs.${name}.config.services.earlyoom.enable) otherHosts then "1" else "0"
  } = 0
  grep -Fq earlyoom ${../../fleet/service-protection.json} && false
  devArgs=${devArgs}
  grep -Fq -- '-m15' "$devArgs"
  grep -Fq -- '-s20' "$devArgs"
  grep -Fq -- '--sort-by-rss' "$devArgs"
  # uid-0 daemons (nix-daemon, journald, osqueryd) are never candidates.
  grep -Fq -- '--ignore-root-user' "$devArgs"
  # Under --sort-by-rss --avoid is only a 3 GiB size bias, which protects
  # nothing against a 9 GiB harness: state owners must be --ignore.
  grep -Fq -- '--avoid' "$devArgs" && false
  sysIgnore=$(sed -n "s/.*--ignore '\([^']*\)'.*/\1/p" "$devArgs")
  sysPrefer=$(sed -n "s/.*--prefer '\([^']*\)'.*/\1/p" "$devArgs")
  test -n "$sysIgnore"
  test -n "$sysPrefer"
  # earlyoom matches the kernel comm, truncated to 15 characters.
  for expendable in bun node chrome chromium MainThread nix qemu-system-x86 qemu-system-aarch64; do
    grep -Eq -- "$sysPrefer" <<<"$expendable"
  done
  # Session anchors and the machine services a root guard could now reach.
  for protected in omp sshd sshd-session systemd systemd-journal systemd-logind dbus-daemon dbus-broker \
    zsh tmux 'tmux: server' tern dockerd containerd containerd-shim rootlesskit slirp4netns caddy; do
    grep -Eq -- "$sysIgnore" <<<"$protected"
    grep -Eq -- "$sysPrefer" <<<"$protected" && false
  done
  # Whole-name anchoring: the daemon is not the client, and a similarly named
  # worker is not a harness.
  grep -Eq -- "$sysPrefer" <<<"nix-daemon" && false
  grep -Eq -- "$sysIgnore" <<<"node" && false

  # dev-01 is where the guard fires on swap that does not exist (#955): it
  # runs the guard above, with a zram device of 25% of RAM and the
  # four swap-on-zram sysctl values. zram-generator (what zramSwap enables)
  # supplies the setup unit and the config that makes the device at activation.
  # One host-wide guard on dev-01: the standard NixOS system service (it
  # signals any owner's process, so nixbld builders and CI containers are
  # reachable), with the user-level one off there and unchanged elsewhere. No
  # notifications or hook, and not a protected service for the disruption
  # preview: stopping the user unit and starting this one is a plain unit change.
  test ${if devConfig.services.earlyoom.enable then "1" else "0"} = 1
  test ${if devConfig.services.earlyoom.enableNotifications then "1" else "0"} = 0
  test ${if devConfig.services.earlyoom.killHook == null then "1" else "0"} = 1
  test ${if userGuardOn "dev-01" then "1" else "0"} = 0
  test ${if userGuardOn "wsl" then "1" else "0"} = 1
  test ${
    if lib.any (name: nixosConfigs.${name}.config.services.earlyoom.enable) otherHosts then "1" else "0"
  } = 0
  grep -Fq earlyoom ${../../fleet/service-protection.json} && false
  devArgs=${devArgs}
  grep -Fq -- '-m15' "$devArgs"
  grep -Fq -- '-s20' "$devArgs"
  grep -Fq -- '--sort-by-rss' "$devArgs"
  grep -Fq -- '--avoid' "$devArgs" && false
  test ${lib.escapeShellArg (builtins.toJSON zramFields)} = '{"algorithm":"zstd","enable":true,"memoryPercent":25,"priority":5}'
  test ${lib.escapeShellArg (builtins.toJSON (lib.getAttrs (lib.attrNames expectedSysctl) devSysctl))} = ${lib.escapeShellArg (builtins.toJSON expectedSysctl)}
  test ${lib.escapeShellArg (builtins.toJSON devConfig.services.zram-generator.settings)} = '{"zram0":{"compression-algorithm":"zstd","swap-priority":5,"zram-size":"25 / 100 * ram"}}'
  test ${if devConfig.systemd.services ? "systemd-zram-setup@" then "1" else "0"} = 1
  test ${if devConfig.environment.etc ? "systemd/zram-generator.conf" then "1" else "0"} = 1
  # Other hosts are unchanged: whether ci-01 or wsl follow is a separate
  # decision with its own evidence, and this pins that nothing leaked.
  test ${if lib.any swapOf otherHosts then "1" else "0"} = 0
  test ${if lib.any (name: sysctlOf name ? "vm.swappiness") otherHosts then "1" else "0"} = 0

  # Both mechanisms are cgroup/systemd features with no macOS analogue.
  test ${if darwinHasSliceDropIn then "1" else "0"} = 0
  test ${if darwinHasEarlyoomService then "1" else "0"} = 0
  mkdir "$out"
''
