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
  # Null when the host registers through dev-01's registrar instead (`registrar`).
  tokenFile ? null,
  # The host's registrar (./myparcelle-ci-registrar.nix): `{ command, keyFile }`, the command that speaks
  # its verbs and the SSH key it uses. Instead of the token, the drain then reads and deletes runners
  # through `list` and `delete`, and `on` exits 75 when the registrar is unreachable
  # (./myparcelle-ci-drain-registrar.bash). Null: the host's own token, as before.
  registrar ? null,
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
  # The removal protocol it shares with the release-first surplus check, the functions of the drain, then,
  # with the registrar, what it replaces, then the dispatch.
  base =
    builtins.readFile ./myparcelle-ci-runner-removal.bash
    + builtins.readFile ./myparcelle-ci-drain.bash;
  dispatch = "(($#)) || {\n  usage >&2\n";
  split = lib.splitString dispatch base;
  program =
    if registrar == null then
      base
    else
      assert lib.assertMsg (
        lib.length split == 2
      ) "myparcelle-ci-drain.bash: the dispatch moved, the registrar's part has no place to go";
      lib.head split + builtins.readFile ./myparcelle-ci-drain-registrar.bash + dispatch + lib.last split;
  script = pkgs.writeShellApplication {
    name = "myparcelle-ci-drain";
    # With the registrar, its part redefines two of the script's functions and reads variables of the other
    # mode that nothing assigns: shellcheck sees the originals as unused and `api` and `repository` as unset.
    excludeShellChecks = lib.optionals (registrar != null) [
      "SC2154"
      "SC2329"
    ];
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.util-linux
    ];
    text = ''
      flag=${lib.escapeShellArg flag}
    ''
    + (
      if registrar == null then
        assert lib.assertMsg (tokenFile != null) "myparcelle-ci-drain: a token file or a registrar";
        ''
          api=${lib.escapeShellArg apiBase}
          repository=${lib.escapeShellArg repository}
          token_file=${lib.escapeShellArg tokenFile}
        ''
      else
        ''
          registrar=${lib.escapeShellArg registrar.command}
          token_file=${lib.escapeShellArg registrar.keyFile}
        ''
    )
    + ''
      systemctl_bin=${lib.escapeShellArg systemctl}
      runner_log=${lib.escapeShellArg runnerLog}
      state_root=${lib.escapeShellArg stateRoot}
      runtime_root=${lib.escapeShellArg runtimeRoot}
      poll=${lib.escapeShellArg (toString pollSeconds)}
      start_wait=${toString startWaitSeconds}
      slots=(${lib.escapeShellArgs (map toString slots)})
    ''
    + program;
  };
in
pkgs.runCommand "myparcelle-ci-drain" { } ''
  install -D -m 0555 ${script}/bin/myparcelle-ci-drain "$out/libexec/atyrode/myparcelle-ci-drain"
''
