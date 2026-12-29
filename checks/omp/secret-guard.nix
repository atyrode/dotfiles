{ pkgs }:

# The OMP secret guard refuses what would expose a secret, lets ordinary
# commands through, and masks credential shapes in results, in the extension and
# in the shapes file OMP applies before a request reaches the model.
pkgs.runCommand "check-omp-secret-guard"
  {
    nativeBuildInputs = [ pkgs.nodejs ];
  }
  ''
    SECRET_GUARD=${../../modules/home/agent-tools/secret-guard.js} \
    SECRET_SHAPES_YML=${../../modules/home/agent-tools/secrets.yml} \
      node --test ${./secret-guard-test.mjs}
    mkdir "$out"
  ''
