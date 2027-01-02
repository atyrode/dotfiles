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

  # The guard as dev-01 really gets it, and what NixOS hosts do about swap.
  # zramSwap has a removed option, so it is read field by field, never as a
  # whole. dev-01 and the CI hosts (fleet/ci-hosts.nix) enable zstd zram at
  # 25% of RAM with swap-on-zram sysctls; other NixOS hosts (wsl) stay without.
  ciHosts = import ../../fleet/ci-hosts.nix;
  zramHosts = [ "dev-01" ] ++ ciHosts;
  zramOf = name: nixosConfigs.${name}.config.zramSwap;
  sysctlOf = name: nixosConfigs.${name}.config.boot.kernel.sysctl;
  devConfig = nixosConfigs.dev-01.config;
  wslConfig = nixosConfigs.wsl.config;
  serviceProtection = lib.importJSON ../../fleet/service-protection.json;
  ovnfsProtected = lib.any (
    entry:
    entry.scope == "system"
    && entry.service == "ovnfs.service"
    && entry.owner == "modules/nixos/ovnfs.nix"
    && (entry.reason or "") != ""
    && (entry.impact or "") != ""
    && !(entry ? sessionsSurvive)
  ) serviceProtection.protected;
  userGuardOn =
    name:
    (lib.head (lib.attrValues nixosConfigs.${name}.config.home-manager.users)).systemd.user.services
      ? atyrode-earlyoom;
  # The host-wide guard's argv, rendered by the standard NixOS module; a pure
  # string, so an aarch64-linux evaluation never builds dev-01's x86_64 closure.
  devArgs = pkgs.writeText "dev-01-earlyoom-args" devConfig.systemd.services.earlyoom.environment.EARLYOOM_ARGS;
  wslArgs = pkgs.writeText "wsl-earlyoom-args" wslConfig.systemd.services.earlyoom.environment.EARLYOOM_ARGS;
  zramFieldsOf =
    name:
    let
      zram = zramOf name;
    in
    {
      inherit (zram)
        enable
        algorithm
        memoryPercent
        priority
        ;
    };
  swapOf = name: (zramOf name).enable || nixosConfigs.${name}.config.swapDevices != [ ];
  systemEarlyoomHosts = [
    "dev-01"
    "wsl"
  ];
  otherHosts = lib.filter (name: !(builtins.elem name systemEarlyoomHosts)) (
    lib.attrNames nixosConfigs
  );
  nonZramHosts = lib.filter (name: !(builtins.elem name zramHosts)) (lib.attrNames nixosConfigs);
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
  test "$userArgs" = "-m 15 -s 20 -r 0 --avoid '^(sshd|systemd|dbus-daemon|zsh|tmux.*|omp|ovnfs)\$' --prefer '^(bun|node|chrome|chromium|MainThread)\$'"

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

  # One host-wide guard on dev-01 and wsl: the standard NixOS system service
  # (it signals any owner's process, so nixbld builders and CI containers are
  # reachable), with the user-level one off there and unchanged on portable
  # profiles. No notifications or hook, and not a protected service for the
  # disruption preview.
  test ${if devConfig.services.earlyoom.enable then "1" else "0"} = 1
  test ${if devConfig.services.earlyoom.enableNotifications then "1" else "0"} = 0
  test ${if devConfig.services.earlyoom.killHook == null then "1" else "0"} = 1
  test ${if wslConfig.services.earlyoom.enable then "1" else "0"} = 1
  test ${if wslConfig.services.earlyoom.enableNotifications then "1" else "0"} = 0
  test ${if wslConfig.services.earlyoom.killHook == null then "1" else "0"} = 1
  test ${if wslConfig.systemd.oomd.enable then "1" else "0"} = 0
  test ${if userGuardOn "dev-01" then "1" else "0"} = 0
  test ${if userGuardOn "wsl" then "1" else "0"} = 0
  test ${
    if lib.any (name: nixosConfigs.${name}.config.services.earlyoom.enable) otherHosts then "1" else "0"
  } = 0
  if grep -Fq earlyoom ${../../fleet/service-protection.json}; then exit 1; fi
  cmp -s ${devArgs} ${wslArgs}
  # ovnfs.service serves every active ~/checkouts/* working tree; restarting or
  # stopping it unmounts them, so it stays protected without sessionsSurvive.
  test ${if ovnfsProtected then "1" else "0"} = 1
  devArgs=${devArgs}
  grep -Fq -- '-m15' "$devArgs"
  grep -Fq -- '-s20' "$devArgs"
  grep -Fq -- '--sort-by-rss' "$devArgs"
  # uid-0 daemons (nix-daemon, journald, osqueryd) are never candidates.
  grep -Fq -- '--ignore-root-user' "$devArgs"
  # Under --sort-by-rss --avoid is only a 3 GiB size bias, which protects
  # nothing against a 9 GiB harness: state owners must be --ignore.
  if grep -Fq -- '--avoid' "$devArgs"; then exit 1; fi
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
    zsh tmux 'tmux: server' tern dockerd containerd containerd-shim rootlesskit slirp4netns caddy nsncd ovnfs; do
    grep -Eq -- "$sysIgnore" <<<"$protected"
    if grep -Eq -- "$sysPrefer" <<<"$protected"; then exit 1; fi
  done
  # Whole-name anchoring: the daemon is not the client, and a similarly named
  # worker is not a harness.
  if grep -Eq -- "$sysPrefer" <<<"nix-daemon"; then exit 1; fi
  if grep -Eq -- "$sysIgnore" <<<"node"; then exit 1; fi

  # zram-generator supplies the setup unit and config that create swap devices
  # at activation on dev-01 and the CI hosts.
  ${lib.concatMapStringsSep "\n" (name: ''
    test ${lib.escapeShellArg (builtins.toJSON (zramFieldsOf name))} = '{"algorithm":"zstd","enable":true,"memoryPercent":25,"priority":5}'
    test ${lib.escapeShellArg (builtins.toJSON (lib.getAttrs (lib.attrNames expectedSysctl) (sysctlOf name)))} = ${lib.escapeShellArg (builtins.toJSON expectedSysctl)}
    test ${
      lib.escapeShellArg (builtins.toJSON nixosConfigs.${name}.config.services.zram-generator.settings)
    } = '{"zram0":{"compression-algorithm":"zstd","swap-priority":5,"zram-size":"25 / 100 * ram"}}'
    test ${
      if nixosConfigs.${name}.config.systemd.services ? "systemd-zram-setup@" then "1" else "0"
    } = 1
    test ${
      if nixosConfigs.${name}.config.environment.etc ? "systemd/zram-generator.conf" then "1" else "0"
    } = 1
  '') zramHosts}
  # Non-zram NixOS hosts (wsl) stay unchanged: pin that nothing leaked.
  test ${if nonZramHosts != [ ] then "1" else "0"} = 1
  test ${if lib.any swapOf nonZramHosts then "1" else "0"} = 0
  test ${if lib.any (name: sysctlOf name ? "vm.swappiness") nonZramHosts then "1" else "0"} = 0

  # Both mechanisms are cgroup/systemd features with no macOS analogue.
  test ${if darwinHasSliceDropIn then "1" else "0"} = 0
  test ${if darwinHasEarlyoomService then "1" else "0"} = 0
  mkdir "$out"
''
