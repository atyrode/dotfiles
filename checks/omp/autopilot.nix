{ lib, pkgs }:

# The autopilot plugin: its pure functions, then the dial, the checks
# and the limits on agents that start agents in a real OMP.
let
  package = ../../modules/home/omp-autopilot;
  fixture = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./autopilot_fixture.py
      ./autopilot-dial-test.py
      ./autopilot-threads-test.py
      ./autopilot-waits-test.py
    ];
  };
in
pkgs.runCommand "check-omp-autopilot"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.bun
      pkgs.gitMinimal
      pkgs.python3
    ];
  }
  ''
    HOME="$TMPDIR" bun test ${package}
    for test in dial waits threads; do
      python3 ${fixture}/autopilot-$test-test.py ${../../ci/check-agent-context.py} ${lib.getExe pkgs.omp} ${package}
    done
    mkdir "$out"
  ''
