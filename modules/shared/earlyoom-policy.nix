# The agent stack's memory-pressure policy (#955). Two guards share the floors
# and differ in how they choose a victim, because they differ in what they may
# stop:
#
#   system  dev-01's one host-wide guard, the NixOS `services.earlyoom` service
#           (modules/nixos/dev-memory.nix). It holds CAP_KILL, so it can stop any
#           non-root owner's process: nixbld builders and CI containers included.
#   user    the per-user service of the OMP contract
#           (modules/home/agent-tools/contract.nix), on every host without the
#           system guard (wsl, portable profiles). Unprivileged: it can only stop
#           its own user's processes. Its arguments are deliberately what they
#           were before #955 (score-based selection, --avoid); see below.
#
# When either acts. earlyoom acts only while available memory AND free swap are
# both under their floors (`earlyoom -h`: "both memory and swap must be below
# minimum"). Without any swap device the swap test is vacuously true, so the
# guard degenerates to the memory floor alone and ends work on every transient
# dip; a host without swap should not run these floors (#955: dev-01 had no
# swap and took 2,357 attempts in two days). With swap present, 15/20 means:
# under 15% of RAM available and more than 80% of swap in use. That fits swap
# on zram, where "swap nearly full" also means "RAM nearly full of compressed
# pages": while the device has room the kernel can still reclaim, so a burst
# makes the machine slower (visible as memory pressure stall) instead of costing
# a job; the guard is the backstop for when reclaim has run out. Each floor
# also has a SIGKILL level at half its value (7.5% / 10%) that earlyoom adds.
#
# System guard: victim selection. earlyoom ranks every process on the host,
# whoever owns it. `--sort-by-rss` picks the largest, which is what "largest
# expendable worker" means; the default picks the highest kernel oom_score,
# which a small process with a raised oom_score_adj wins (#955: 184 attempts on
# `sleep`, freeing nothing). Under --sort-by-rss earlyoom adds 3 GiB to the size
# of a --prefer match and subtracts 3 GiB for --avoid: a bias, and against a
# 9 GiB harness a bias of 3 GiB protects nothing. State owners and machine
# services are therefore listed under --ignore, which removes them from the
# candidates, and `--ignore-root-user` removes every uid-0 process (nix-daemon,
# journald, osqueryd, the root daemons), which is not worth stopping for a few
# MiB. Not everything else is then protected: a neutral process (a database in
# a container, say) is chosen only when it is larger than every preferred
# process by more than 3 GiB, the bias --prefer adds. When no candidate is left
# at all, earlyoom logs "Could not find a process to kill" and tries again; it
# does not hand over to the kernel, which acts independently only if an
# allocation actually fails, and then ranks by its own oom_score (the harness
# first: no unprivileged mechanism lowers that).
#
# Workloads cannot volunteer through oom_score_adj: with --sort-by-rss it
# neither selects nor excludes (only -1000 is skipped). The supported way to be
# a first victim is to run as a process whose name is in the --prefer list, and
# a new kind of recreatable worker is added to that list here; there is
# deliberately no per-workload escape.
#
# Policy. An `omp` session holds conversation state and in-flight edits that
# nothing can reconstruct, and the terminal and machine infrastructure around
# it anchors even more of it: tmux, sshd, zsh, systemd and its helpers, the
# D-Bus daemons, the container engines (`dockerd`, `containerd`, `rootlesskit`,
# `slirp4netns`: the repo's own service protection already treats both docker
# units as protected), the web edge (`caddy`) and the name service cache
# (`nsncd`, which runs as `nscd`, not root) are ignored. So is `ovnfs`, the
# checkout daemon: every agent's workspace is a view it serves, so stopping it
# stops them all at once, and the largest process on the host (15 GB for 197
# checkouts, 9 Dec 2026) is exactly what --sort-by-rss picks first. Its own
# bound is the watcher's alert and the operator's pruning of finished
# checkouts, not a kill (docs/agent-tools.md § Isolated checkouts). `tern` is the
# daemon every `omp` session's shell hangs off, the role tmux plays elsewhere:
# stopping it disconnects them all. `sshd-session` is the per-login SSH process
# of current OpenSSH. The harness's helper processes whose comm differs
# (`omp daemon`) are deliberately not listed; whether they own state is for the
# harness to say.
# What a session *spawns* is the opposite: language servers, watchers, bundlers,
# headless Chrome, `nix` clients and QEMU guests are the unbounded half, they
# are what actually grows, and each is recreated on demand: those are
# preferred, largest first. `MainThread` is preferred because Node renames the
# main thread of the TypeScript servers, which are routinely the single largest
# processes here. `tsgo`, the native TypeScript compiler, runs under its own
# name and holds over 3 GiB during a large type check; left neutral, a
# preferred worker a fraction of its size goes first. Patterns are anchored to
# the whole process name (the kernel's 15-character comm), so Chromium's
# `chromium` processes need their own entry (`chrome` alone never matches) and
# QEMU's `qemu-system-x86_64` arrives truncated, hence `qemu-system-.*`. `nix`
# is the client only; `nix-daemon` is not matched.
#
# User guard. Unchanged by #955 on purpose: score-based selection with --avoid,
# no --sort-by-rss and no `qemu-system-.*`. Unprivileged, it can only stop its
# own user's processes; with --sort-by-rss it would rank other users' (nixbld,
# CI containers) larger processes first, be refused, and retry the same one
# every second. The score-based order gives its own user's processes a lead
# (they start at oom_score_adj 200, daemon-launched builders at 0), which keeps
# that from happening. A host where that matters moves to the system guard.
let
  systemIgnore = "^(sshd|sshd-session|systemd.*|dbus.*|zsh|tmux.*|omp|tern|ovnfs|dockerd|containerd.*|rootlesskit|slirp4netns|caddy|nsncd)$";
  systemPrefer = "^(bun|node|chrome|chromium|MainThread|nix|tsgo|qemu-system-.*)$";
in
{
  memoryPercent = 15;
  swapPercent = 20;

  system = {
    ignore = systemIgnore;
    prefer = systemPrefer;
    # Everything but the floors and the report interval, in argv order.
    args = [
      "--sort-by-rss"
      "--ignore-root-user"
      "--ignore"
      systemIgnore
      "--prefer"
      systemPrefer
    ];
  };

  user = {
    avoid = "^(sshd|systemd|dbus-daemon|zsh|tmux.*|omp|ovnfs)$";
    prefer = "^(bun|node|chrome|chromium|MainThread)$";
  };
}
