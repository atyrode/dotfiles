# The admission drain of a CI host's runner slots (./myparcelle-ci-host.nix):
# the one root command that stops new jobs from reaching the slots so a host
# change can wait for the running ones. A helper, not a command: it sits under
# libexec/atyrode and is reached at a fixed root-owned path in /etc, never on
# PATH. Every path and endpoint is an argument so the check can run the same
# script against a fake GitHub and a fake systemctl; the host passes the real
# ones.
{
  pkgs,
  # Slot numbers, as the host's units name them (myparcelle-ci-runner-<n>).
  slots,
  repository,
  # Root-only; the token reaches curl on stdin, never argv or the environment.
  tokenFile,
  # Present while the drain is on; the slot units' ConditionPathExists names it.
  flag,
  apiBase ? "https://api.github.com",
  systemctl ? "${pkgs.systemd}/bin/systemctl",
  # `<runnerLog> <slot>` prints the slot's runner container log (the CI
  # account's Docker, so root cannot reach it directly) and fails if it cannot.
  runnerLog,
  stateRoot ? "/var/lib",
  runtimeRoot ? "/run",
  pollSeconds ? 5,
  # How long `on` waits for a slot that is still starting (and has no
  # registration yet) to mint one or to stop.
  startWaitSeconds ? 120,
}:
let
  inherit (pkgs) lib;
  script = pkgs.writeShellApplication {
    name = "myparcelle-ci-drain";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.util-linux
    ];
    text = ''
      flag=${lib.escapeShellArg flag}
      api=${lib.escapeShellArg apiBase}
      repository=${lib.escapeShellArg repository}
      token_file=${lib.escapeShellArg tokenFile}
      systemctl_bin=${lib.escapeShellArg systemctl}
      runner_log=${lib.escapeShellArg runnerLog}
      state_root=${lib.escapeShellArg stateRoot}
      runtime_root=${lib.escapeShellArg runtimeRoot}
      poll=${lib.escapeShellArg (toString pollSeconds)}
      start_wait=${toString startWaitSeconds}
      slots=(${lib.escapeShellArgs (map toString slots)})
    ''
    + builtins.readFile ./myparcelle-ci-runner-removal.bash
    + builtins.readFile ./myparcelle-ci-drain.bash;
  };
in
pkgs.runCommand "myparcelle-ci-drain" { } ''
  install -D -m 0555 ${script}/bin/myparcelle-ci-drain "$out/libexec/atyrode/myparcelle-ci-drain"
''
