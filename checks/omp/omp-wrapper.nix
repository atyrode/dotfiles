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
        unset OMP_PROFILE PI_CODING_AGENT_DIR PI_CONFIG_DIR
        # A resume hint emitted by a profiled session is usable verbatim.
        resume_id=019f6386-bbf6-7000-8e5c-8d88e87e3907
        mkdir -p "$HOME/.omp/profiles/alternate/agent/sessions/-dotfiles"
        touch "$HOME/.omp/profiles/alternate/agent/sessions/-dotfiles/2026-07-15T02-06-42-166Z_$resume_id.jsonl"
        ${configuredStub}/bin/omp --resume "''${resume_id:0:12}" > "$TMPDIR/actual"
        printf '%s\n' --profile alternate --resume "''${resume_id:0:12}" > "$TMPDIR/expected"
        diff -u "$TMPDIR/expected" "$TMPDIR/actual"
        ${configuredStub}/bin/omp --restore "''${resume_id:0:12}" > "$TMPDIR/actual"
        printf '%s\n' --profile alternate --restore "''${resume_id:0:12}" > "$TMPDIR/expected"
        diff -u "$TMPDIR/expected" "$TMPDIR/actual"

        # Explicit state selection always wins, even when another profile
        # contains the same resume target.
        ${configuredStub}/bin/omp --profile explicit --resume "$resume_id" > "$TMPDIR/actual"
        printf '%s\n' --profile explicit --resume "$resume_id" > "$TMPDIR/expected"
        diff -u "$TMPDIR/expected" "$TMPDIR/actual"

        default_id=029f6386-bbf6-7000-8e5c-8d88e87e3907
        mkdir -p "$HOME/.omp/agent/sessions/-project"
        touch "$HOME/.omp/agent/sessions/-project/2026-07-15T03-00-00-000Z_$default_id.jsonl"
        ${configuredStub}/bin/omp --resume="$default_id" > "$TMPDIR/actual"
        printf '%s\n' "--resume=$default_id" > "$TMPDIR/expected"
        diff -u "$TMPDIR/expected" "$TMPDIR/actual"

        mkdir -p "$HOME/.omp/profiles/candidate/agent/sessions/-dotfiles"
        touch "$HOME/.omp/profiles/candidate/agent/sessions/-dotfiles/2026-07-15T04-00-00-000Z_$resume_id.jsonl"
        set +e
        ${configuredStub}/bin/omp -r"''${resume_id:0:12}" \
          > "$TMPDIR/ambiguous.out" 2> "$TMPDIR/ambiguous.err"
        ambiguous_status=$?
        set -e
        test "$ambiguous_status" -eq 2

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
          --omp ${configuredStub}/bin/omp \
          --session-id "$resume_id"

        mkdir "$out"
  ''
