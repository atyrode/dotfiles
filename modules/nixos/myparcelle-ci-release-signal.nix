# Release-first runner registration of a CI host (./myparcelle-ci-host.nix;
# tyrode-dev/myParcelle#6224, option (a)): the one root helper that decides, as a
# slot mints its runner, whether it registers with the release-first labels, and
# that removes such a runner again when it is surplus. A helper, not a command: it
# sits under libexec/atyrode and is reached by store path from the mint step and
# its transient timers, and at a fixed root-owned path in /etc for the
# operator's `status`, never on PATH. Every path and endpoint is an argument so
# the check can run the same script against a fake GitHub, a fake systemctl and
# a fake systemd-run; the host passes the real ones.
{
  pkgs,
  host,
  repository,
  # `off` (the default of every host: the script then answers `normal` without
  # reading anything), `queued` or `prearm`.
  mode,
  # `parity`: a qualification is release-first when its head SHA's last hex digit
  # is even (the rehearsal's A/B); `all`: every qualification.
  assignment ? "parity",
  # The slots that may register release-first (never the production-image slot)
  # and the per-host cap (heavy slots - 1), both derived by the host module from
  # its own slot list.
  switchable,
  cap,
  # The labels a release qualification's pool jobs fit, and the union of the
  # labels a normal heavy slot carries (what a host-bound job of the same run asks).
  queueLabels,
  normalLabels,
  # The host runner token, myparcelle-ci-github-token (runner list, single-runner read and delete), and the
  # host's own Actions: read token (runs and jobs); both root-only, both reach curl
  # on stdin only.
  tokenFile,
  signalTokenFile,
  # The emergency flag `off` lives here; root-owned, outside the CI account's home.
  stateDirectory ? "/var/lib/myparcelle-ci-release-first",
  # Cache, ETags, call budget and mint log; tmpfs, so a reboot starts clean.
  runDirectory ? "/run/myparcelle-ci-release-first",
  # The drain's flag; the drain's lock sits beside it.
  drainFlag,
  runnerLog,
  apiBase ? "https://api.github.com",
  systemctl ? "${pkgs.systemd}/bin/systemctl",
  systemdRun ? "${pkgs.systemd}/bin/systemd-run",
  runtimeRoot ? "/run",
  cacheSeconds ? 30,
  freshSeconds ? 90,
  staleSeconds ? 300,
  timerSeconds ? 30,
  callSeconds ? 10,
  # No new call starts after this many seconds of one refresh, so a mint waits
  # for the signal at most about this plus one call's timeout.
  callDeadlineSeconds ? 10,
  lockWaitSeconds ? 5,
  # Abort at this many quota-charged calls an hour, counted per host (600: ci-01
  # alone on its owner; for one owner across three hosts set 400 on each, so the
  # account stays at 1,200 an hour), and below this much quota left.
  budgetAbort ? 600,
  floorRemaining ? 1000,
}:
let
  inherit (pkgs) lib;
  script = pkgs.writeShellApplication {
    name = "myparcelle-ci-release-signal";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.gawk
      pkgs.gnugrep
      pkgs.gnused
      pkgs.jq
      pkgs.util-linux
    ];
    text = ''
      mode=${lib.escapeShellArg mode}
      assignment=${lib.escapeShellArg assignment}
      host=${lib.escapeShellArg host}
      repository=${lib.escapeShellArg repository}
      api=${lib.escapeShellArg apiBase}
      token_file=${lib.escapeShellArg tokenFile}
      signal_token_file=${lib.escapeShellArg signalTokenFile}
      state_dir=${lib.escapeShellArg stateDirectory}
      run_dir=${lib.escapeShellArg runDirectory}
      drain_flag=${lib.escapeShellArg drainFlag}
      runner_log=${lib.escapeShellArg runnerLog}
      systemctl_bin=${lib.escapeShellArg systemctl}
      systemd_run_bin=${lib.escapeShellArg systemdRun}
      runtime_root=${lib.escapeShellArg runtimeRoot}
      switchable=(${lib.escapeShellArgs (map toString switchable)})
      cap=${toString cap}
      q_labels=(${lib.escapeShellArgs queueLabels})
      n_labels=(${lib.escapeShellArgs normalLabels})
      cache_seconds=${toString cacheSeconds}
      fresh_seconds=${toString freshSeconds}
      stale_seconds=${toString staleSeconds}
      timer_seconds=${toString timerSeconds}
      call_seconds=${toString callSeconds}
      call_deadline=${toString callDeadlineSeconds}
      lock_wait=${toString lockWaitSeconds}
      budget_abort=${toString budgetAbort}
      floor_remaining=${toString floorRemaining}
    ''
    + builtins.readFile ./myparcelle-ci-runner-removal.bash
    + builtins.readFile ./myparcelle-ci-release-signal.bash;
  };
in
pkgs.runCommand "myparcelle-ci-release-signal" { } ''
  install -D -m 0555 ${script}/bin/myparcelle-ci-release-signal "$out/libexec/atyrode/myparcelle-ci-release-signal"
''
