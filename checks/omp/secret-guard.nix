{ pkgs }:

# The OMP secret guard refuses what would expose a secret, lets ordinary
# commands through, and masks credential shapes in results.
pkgs.runCommand "check-omp-secret-guard"
  {
    nativeBuildInputs = [ pkgs.nodejs ];
  }
  ''
    SECRET_GUARD=${../../modules/home/agent-tools/secret-guard.js} node --test ${./secret-guard-test.mjs}
    mkdir "$out"
  ''
