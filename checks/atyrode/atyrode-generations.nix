{ atyrode, pkgs }:

let
  fixtures = import ../lib/atyrode-fixtures.nix { inherit pkgs; };
in
pkgs.runCommand "check-atyrode-generations"
  {
    nativeBuildInputs = [
      atyrode
      pkgs.jq
    ]
    ++ pkgs.lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.util-linux;
  }
  ''
    ${fixtures.base}
    ${fixtures.gitNh}
    ${fixtures.identity}
    # Stub nix-env's generation listing (rollback reads it).
    cat > "$TMPDIR/bin/nix-env" <<'EOF'
    #!${pkgs.runtimeShell}
    if [[ "''${ATYRODE_NIX_ENV_MALFORMED:-0}" == 1 ]]; then
      echo 'not a generation row'
      exit 0
    fi
    case "$*" in
      *--list-generations*)
        echo "  1   2026-05-01 10:00:00"
        echo "  2   2026-06-01 10:00:00"
        echo "  3   2026-07-01 10:00:00   (current)" ;;
    esac
    EOF
    chmod +x "$TMPDIR/bin/nix-env"
    export ATYRODE_NIX_ENV="$TMPDIR/bin/nix-env"
    mkdir -p "$XDG_STATE_HOME/nix/profiles"
    touch "$XDG_STATE_HOME/nix/profiles/home-manager"
    export ATYRODE_GEN_PROFILE="$XDG_STATE_HOME/nix/profiles/home-manager"
    ln -s "$ATYRODE_TEST_CANDIDATE" "$ATYRODE_GEN_PROFILE-2-link"

    # A system profile without /run/current-system: the boot job did not run.
    # Refused before anything is resolved or downloaded, with the way back.
    lost_link() {
      ATYRODE_GEN_PROFILE="$ATYRODE_TEST_CURRENT" _ATYRODE_TEST_CURRENT_SYSTEM="$TMPDIR/lost-link" "$@" 2>&1
    }
    set +e
    lost="$(lost_link atyrode apply)"
    lost_status="$?"
    set -e
    test "$lost_status" = 69 || { echo "a lost system link must refuse apply: $lost_status $lost" >&2; exit 1; }
    grep -qF "sudo ln -sfn \"\$(readlink -f $ATYRODE_TEST_CURRENT)\" $TMPDIR/lost-link" <<<"$lost" \
      || { echo "the refusal must say how to put the link back: $lost" >&2; exit 1; }
    if grep -qE 'ls-remote|nix build' <<<"$lost"; then
      echo "a lost system link must refuse before any download: $lost" >&2
      exit 1
    fi
    # A plan compares nothing, so it still works.
    lost_link atyrode apply --repo "$HOME/nix-dotfiles" --plan > /dev/null

    # Exercise the packaged local-qwen lease/reaper lifecycle state machine.
    ${pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
      ${pkgs.runtimeShell} ${../fixtures/local-qwen-lifecycle.sh} ${atyrode}/libexec/atyrode-runtime
    ''}
    # ATYRODE_GIT / ATYRODE_NH are honoured only under test hooks. That seam is
    # asserted behaviourally in checks/atyrode/atyrode-apply.nix: a stub reachable only
    # through the env var IS used by this test-hooks build, and a production
    # build refuses the command instead of driving the real git/nh.

    # clean is nh clean under this machine's activation. The fixture host is
    # standalone Home Manager, so nh cleans the user's profiles; a bare run asks
    # nh for the default rollback window (5 generations plus everything newer
    # than 30d, #21) and leaves the store collection to nh, so the current
    # generation and the configured rollback set can never be destroyed. Pinned
    # on the argv nh is actually given, and on the announcement: a confirm
    # answers "may I", only the argv answers "with what".
    rm -f "$TMPDIR/nh-args"
    default_retention="$(atyrode clean --yes 2>&1 >/dev/null)"
    grep -qxF 'clean user --keep 5 --keep-since 30d' "$TMPDIR/nh-args" \
      || { echo "bare clean must ask nh for the default retention window: $(cat "$TMPDIR/nh-args")" >&2; exit 1; }
    grep -qE '^\$ .*clean user --keep 5 --keep-since 30d$' <<<"$default_retention" \
      || { echo "clean must announce nh's full argv: $default_retention" >&2; exit 1; }
    # Without --yes the confirmation is nh's own, in front of nh's plan; a dry
    # run is nh's dry run and has nothing to ask.
    atyrode clean --keep 3 --keep-since 7d >/dev/null 2>&1
    grep -qxF 'clean user --keep 3 --keep-since 7d --ask' "$TMPDIR/nh-args" \
      || { echo "clean without --yes must leave the confirmation to nh: $(cat "$TMPDIR/nh-args")" >&2; exit 1; }
    atyrode clean --dry-run >/dev/null 2>&1
    grep -qxF 'clean user --keep 5 --keep-since 30d --dry' "$TMPDIR/nh-args" \
      || { echo "a dry clean must be nh's dry run and ask nothing: $(cat "$TMPDIR/nh-args")" >&2; exit 1; }
    # A system activation owns every profile on the machine, and nh elevates
    # for that itself.
    ATYRODE_HOST=dev-01 atyrode clean --dry-run >/dev/null 2>&1
    grep -qxF 'clean all --keep 5 --keep-since 30d --dry' "$TMPDIR/nh-args" \
      || { echo "a NixOS host must clean every profile: $(cat "$TMPDIR/nh-args")" >&2; exit 1; }
    # nh's failure is clean's failure, carried with nh's own exit status rather
    # than dressed up as a success or a different error.
    set +e
    ATYRODE_NH_FAIL=1 atyrode clean --yes >/dev/null 2>&1
    clean_fail_status="$?"
    set -e
    test "$clean_fail_status" = 1 \
      || { echo "clean must exit with nh's status when nh fails (exit $clean_fail_status)" >&2; exit 1; }

    # rollback refuses the generation that is already current (#3 in the stub
    # listing) as a usage error, so the running configuration can't be rolled
    # onto itself.
    set +e
    rollback_current="$(atyrode rollback --to 3 --yes 2>&1 >/dev/null)"
    rollback_current_status="$?"
    set -e
    test "$rollback_current_status" = 64 \
      || { echo "rollback onto the current generation must be refused (exit $rollback_current_status): $rollback_current" >&2; exit 1; }

    # rollback is dispatched to its implementation, not reserved: it reaches
    # real behaviour instead of dying "reserved for a follow-up issue". The
    # only generation link the fixture places is #2, so a dry run that exits
    # zero has resolved the previous generation and nothing else; and a dry
    # run never announces the activation, because it never runs one.
    set +e
    rollback_previous="$(atyrode rollback --dry-run --yes 2>&1 >/dev/null)"
    rollback_previous_status="$?"
    set -e
    test "$rollback_previous_status" = 0 \
      || { echo "rollback must default to the previous generation (exit $rollback_previous_status): $rollback_previous" >&2; exit 1; }
    ! grep -qF "$ATYRODE_TEST_CANDIDATE/activate" <<<"$rollback_previous" \
      || { echo "rollback --dry-run must not activate anything: $rollback_previous" >&2; exit 1; }

    # The platform comes from the host registry, not the kernel: a NixOS host
    # that is not WSL rolls back through the system profile and refuses a
    # non-root caller, rather than looking for a Home Manager profile that
    # machine never had.
    set +e
    nixos_rollback="$(ATYRODE_HOST=dev-01 _ATYRODE_TEST_WSL=0 _ATYRODE_TEST_EUID=1000 atyrode rollback --to 2 --yes 2>&1 >/dev/null)"
    nixos_rollback_status="$?"
    set -e
    grep -qF 'roll nixos back from generation 3 to 2' <<<"$nixos_rollback" \
      || { echo "a non-WSL NixOS host must roll back as nixos: $nixos_rollback" >&2; exit 1; }
    grep -qF 'NixOS rollback requires root' <<<"$nixos_rollback" \
      || { echo "a non-WSL NixOS host must take the NixOS rollback path: $nixos_rollback" >&2; exit 1; }
    test "$nixos_rollback_status" = 69 \
      || { echo "non-root NixOS rollback must be unavailable (exit $nixos_rollback_status)" >&2; exit 1; }

    # Every verb answers --help, including doctor and its families.
    for help_verb in apply clean rollback doctor "doctor host" "doctor system" "doctor git" "doctor tools" "doctor provisioning" fleet provision windows context changelog ovnfs "ovnfs clean" session; do
      # shellcheck disable=SC2086
      atyrode $help_verb --help >/dev/null 2>&1 \
        || { echo "atyrode $help_verb --help must exit 0" >&2; exit 1; }
    done

    # doctor keeps the most severe status across families: a host mismatch (65)
    # is not overwritten by later findings (69), and --json carries the verdict
    # in its exit status as well as in the document.
    set +e
    atyrode doctor dev-01 >/dev/null 2>&1
    doctor_mismatch_status="$?"
    atyrode doctor dev-01 --json >"$TMPDIR/doctor.json" 2>/dev/null
    doctor_mismatch_json_status="$?"
    set -e
    test "$doctor_mismatch_status" = 65 \
      || { echo "doctor must keep the host mismatch status (exit $doctor_mismatch_status)" >&2; exit 1; }
    test "$doctor_mismatch_json_status" = 65 \
      || { echo "doctor --json must exit with the verdict (exit $doctor_mismatch_json_status)" >&2; exit 1; }
    jq -e '.ok == false' "$TMPDIR/doctor.json" >/dev/null

    # A family that cannot report makes --json exit 70, as text mode does.
    set +e
    _ATYRODE_TEST_SYSTEM_FIXTURE="$TMPDIR/no-such-fixture" atyrode doctor --json >"$TMPDIR/doctor-null.json" 2>/dev/null
    doctor_null_status="$?"
    set -e
    test "$doctor_null_status" = 70 \
      || { echo "doctor --json with an unreportable family must exit 70 (exit $doctor_null_status)" >&2; exit 1; }
    jq -e '.system == null and .ok == false' "$TMPDIR/doctor-null.json" >/dev/null

    # --help is for known verbs only, and never swallows an option's value.
    set +e
    atyrode doctr --help >/dev/null 2>&1
    unknown_help_status="$?"
    atyrode rollback --to -h >/dev/null 2>&1
    option_value_status="$?"
    set -e
    test "$unknown_help_status" = 64 \
      || { echo "an unknown verb must still exit 64 with --help (exit $unknown_help_status)" >&2; exit 1; }
    test "$option_value_status" = 64 \
      || { echo "rollback --to -h must refuse -h as a generation, not print help (exit $option_value_status)" >&2; exit 1; }

    # A real rollback re-runs activation, which is the same class of change
    # apply makes -- and apply shows its argv. The dry run above deliberately
    # activates nothing, so it can prove the refusal but never this.
    #
    # Linux only, because the fixture host's registry activation is standalone
    # Home Manager, whose activate script is the branch this exercises; on
    # Darwin the same command would need darwin-rebuild.
    ${pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
      rollback_real="$(atyrode rollback --to 2 --yes 2>&1 >/dev/null)"
      grep -qF "$ATYRODE_TEST_CANDIDATE/activate" <<<"$rollback_real" \
        || { echo "rollback must announce the activation it runs: $rollback_real" >&2; exit 1; }
    ''}

    # Colour is opt-in on the outcome: forced on it wraps the announced command
    # in SGR codes, and by default (no tty, no override) the output stays
    # byte-plain so pipes and this harness read clean text. \033 is the ESC that
    # opens every SGR sequence.
    color_out="$(_ATYRODE_TEST_COLOR=1 atyrode clean --keep 3 --yes 2>&1)"
    printf '%s' "$color_out" | grep -q "$(printf '\033')" \
      || { echo 'forced colour must emit ANSI SGR codes' >&2; exit 1; }
    plain_out="$(atyrode clean --keep 3 --yes 2>&1)"
    printf '%s' "$plain_out" | grep -q "$(printf '\033')" \
      && { echo 'default (non-tty) output must stay plain — no ANSI codes' >&2; exit 1; }

    mkdir "$out"
  ''
