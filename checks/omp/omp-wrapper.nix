{ lib, pkgs }:

let
  fixtures = import ../lib/omp-fixtures.nix { inherit lib pkgs; };
  inherit (fixtures) configuredStub;
in
pkgs.runCommand "check-omp-wrapper"
  {
    nativeBuildInputs = [
      pkgs.diffutils
      pkgs.python3
    ];
  }
  ''
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME" "$TMPDIR/project"
        cd "$TMPDIR/project"

        # Forward native options without injecting configuration or extensions.
        ${configuredStub}/bin/omp \
          --config "$TMPDIR/plain.yml" \
          --extension user-extension \
          --profile work \
          --resume models -- --config literal > "$TMPDIR/actual"
        cat > "$TMPDIR/expected" <<EOF
    --config
    $TMPDIR/plain.yml
    --extension
    user-extension
    --profile
    work
    --resume
    models
    --
    --config
    literal
    EOF
        diff -u "$TMPDIR/expected" "$TMPDIR/actual"
        set +e
        ${configuredStub}/bin/omp update \
          > "$TMPDIR/plain-update.out" 2> "$TMPDIR/plain-update.err"
        plain_update_status=$?
        set -e
        test "$plain_update_status" -eq 2

        ${configuredStub}/bin/omp --help config > "$TMPDIR/actual"
        printf '%s\n' '--help' 'config' > "$TMPDIR/expected"
        diff -u "$TMPDIR/expected" "$TMPDIR/actual"

        python3 ${../../ci/check-omp-argv.py} \
          --omp ${configuredStub}/bin/omp

        mkdir "$out"
  ''
