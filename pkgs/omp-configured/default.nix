{
  go,
  gopls,
  lib,
  omp,
  python3,
  runCommand,
  typescript-language-server,
  writeShellApplication,
}:

let
  # gopls shells out to the Go command while loading a workspace. Keep that
  # implementation dependency scoped to the language server instead of making
  # the compiler ambiently available to every OMP tool invocation.
  goplsCommand = writeShellApplication {
    name = "gopls";
    runtimeInputs = [ go ];
    text = ''
      exec ${lib.getExe gopls} "$@"
    '';
  };
  ompDefault = writeShellApplication {
    name = "omp";
    runtimeInputs = [
      goplsCommand
      python3
      typescript-language-server
    ];
    text = ''
      if [[ "''${1:-}" == update ]]; then
        printf '%s\n' "OMP is managed by Nix. Update the pinned derivation, then run 'atyrode apply'." >&2
        exit 2
      fi

      # Upstream's end-of-session hint omits the active profile, so make a bare
      # UUID resume target profile-aware without changing explicit state choices.
      # `--restore` selects its session exactly as `--resume` does.
      args=( "$@" )
      resume_target=""
      explicit_state=false
      for (( i = 0; i < ''${#args[@]}; i++ )); do
        arg="''${args[$i]}"
        case "$arg" in
          --profile|--session-dir)
            explicit_state=true
            (( i += 1 ))
            ;;
          --profile=*|--session-dir=*)
            explicit_state=true
            ;;
          --resume|-r|--restore)
            if (( i + 1 < ''${#args[@]} )) && [[ "''${args[$((i + 1))]}" != -* ]]; then
              resume_target="''${args[$((i + 1))]}"
            fi
            ;;
          --resume=*|--restore=*)
            resume_target="''${arg#*=}"
            ;;
          -r?*)
            resume_target="''${arg#-r}"
            ;;
          --)
            break
            ;;
        esac
      done

      if [[ -z "''${OMP_PROFILE:-}" && -z "''${PI_CODING_AGENT_DIR:-}" &&
        -z "''${PI_CONFIG_DIR:-}" && "$explicit_state" == false &&
        "$resume_target" =~ ^[0-9a-fA-F-]{8,36}$ ]]; then
        config_root="$HOME/.omp"
        matched_default=false
        matched_profiles=()
        shopt -s nullglob globstar

        for session in "$config_root/agent/sessions"/**/*.jsonl; do
          session_id="''${session##*_}"
          session_id="''${session_id%.jsonl}"
          if [[ "$session_id" == "$resume_target"* ]]; then
            matched_default=true
            break
          fi
        done

        for profile_root in "$config_root/profiles/"*/agent/sessions; do
          profile="''${profile_root#"$config_root/profiles/"}"
          profile="''${profile%%/*}"
          for session in "$profile_root"/**/*.jsonl; do
            session_id="''${session##*_}"
            session_id="''${session_id%.jsonl}"
            if [[ "$session_id" == "$resume_target"* ]]; then
              matched_profiles+=( "$profile" )
              break
            fi
          done
        done

        match_count=''${#matched_profiles[@]}
        if [[ "$matched_default" == true ]]; then
          (( match_count += 1 ))
        fi
        if (( match_count == 1 )) && [[ "$matched_default" == false ]]; then
          args=( --profile "''${matched_profiles[0]}" "''${args[@]}" )
        elif (( match_count > 1 )); then
          printf 'Error: Resume target "%s" matches sessions in multiple OMP state roots; pass --profile explicitly.\n' \
            "$resume_target" >&2
          exit 2
        fi
      fi

      # Upstream's late startup listener can miss the prepaint event. An explicit
      # cwd avoids that race until the upstream startup fix is released.
      if [[ -t 0 && -t 1 ]] &&
        { (( ''${#args[@]} == 0 )) || { (( ''${#args[@]} == 1 )) && [[ "''${args[0]}" == --no-session ]]; }; }; then
        args=( --cwd "$PWD" "''${args[@]}" )
      fi

      exec ${lib.getExe omp} "''${args[@]}"
    '';
  };
in
runCommand "omp-configured-${lib.getVersion omp}"
  {
    pname = "omp-configured";
    version = lib.getVersion omp;

    passthru = {
      rawOmp = omp;
      inherit goplsCommand;
    };

    meta = omp.meta // {
      description = "OMP launcher with Nix-provided language servers";
      mainProgram = "omp";
    };
  }
  ''
    mkdir -p "$out/bin" "$out/share/zsh/site-functions"
    ln -s ${lib.getExe ompDefault} "$out/bin/omp"
    ln -s ${omp}/share/zsh/site-functions/_omp "$out/share/zsh/site-functions/_omp"
  ''
