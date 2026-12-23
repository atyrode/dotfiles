{ lib, pkgs }:

# The operator's away switch writes the shared file safely, shows its state and
# tells each session once, including when the file is missing or damaged.
pkgs.runCommand "check-omp-away-switch"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.gitMinimal
      pkgs.python3
    ];
  }
  ''
    python3 ${./away-switch-test.py} ${../../ci/check-agent-context.py} ${lib.getExe pkgs.omp} \
      ${../../modules/home/agent-tools/away-switch.js}
    mkdir "$out"
  ''
