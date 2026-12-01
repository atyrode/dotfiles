# The agent stack's memory-pressure policy (#955), written once and consumed by
# both ways of running earlyoom: the host-wide system service on dev-01
# (modules/nixos/dev-memory.nix) and the per-user service of the OMP contract
# (modules/home/agent-tools/contract.nix) everywhere else.
#
# When it acts. earlyoom acts only while available memory AND free swap are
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
# Victim selection. `--sort-by-rss` picks the largest process, which is what
# "largest expendable worker" means; the default picks the highest kernel
# oom_score, which a small process with a raised oom_score_adj wins (#955: 184
# attempts on `sleep`, freeing nothing). Under --sort-by-rss earlyoom adds
# 3 GiB to the size of a --prefer match and subtracts 3 GiB for --avoid: a
# bias, and against a 9 GiB harness a bias of 3 GiB protects nothing. State
# owners are therefore listed under --ignore, which removes them from the
# candidates. If only they are left the guard finds no victim and the kernel's
# own OOM killer decides, as on a host without the guard.
#
# Workloads cannot volunteer through oom_score_adj: with --sort-by-rss it
# neither selects nor excludes (only -1000 is skipped). The supported way to be
# a first victim is to run as a process whose name is in the --prefer list, and
# a new kind of recreatable worker is added to that list here; there is
# deliberately no per-workload escape.
#
# Policy. An `omp` session holds conversation state and in-flight edits that
# nothing can reconstruct, and the terminal and machine infrastructure around
# it (tmux, sshd, systemd, zsh) anchors even more of it: those are ignored.
# `tern` is the daemon every `omp` session's shell hangs off, the role tmux
# plays elsewhere: stopping it disconnects them all. `sshd-session` is the
# per-login SSH process of current OpenSSH. The harness's helper processes
# whose comm differs (`omp daemon`) are deliberately not listed; whether they
# own state is for the harness to say.
# What a session *spawns* is the opposite: language servers, watchers, bundlers,
# headless Chrome, `nix` clients and QEMU guests are the unbounded half, they
# are what actually grows, and each is recreated on demand: those are
# preferred, largest first. Anything else (a database, a container engine) is
# neutral: it is chosen only when it is larger than every preferred process by
# more than 3 GiB, the bias --prefer adds.
# `MainThread` is preferred because Node renames the main thread of the
# TypeScript servers, which are routinely the single largest processes here.
# Patterns are anchored to the whole process name (the kernel's 15-character
# comm), so Chromium's `chromium` processes need their own entry (`chrome` alone
# never matches) and QEMU's `qemu-system-x86_64` arrives truncated, hence
# `qemu-system-.*`. `nix` is the client only; `nix-daemon` is not matched.
rec {
  memoryPercent = 15;
  swapPercent = 20;
  ignore = "^(sshd|sshd-session|systemd|dbus-daemon|zsh|tmux.*|omp|tern)$";
  prefer = "^(bun|node|chrome|chromium|MainThread|nix|qemu-system-.*)$";
  # Everything but the floors and the report interval, in argv order.
  args = [
    "--sort-by-rss"
    "--ignore"
    ignore
    "--prefer"
    prefer
  ];
}
