{ pkgs }:

let
  plainSettings = ../../pkgs/omp-configured/config/plain-seed.yml;
  modelsSeed = ../../pkgs/omp-configured/config/models-seed.yml;
in
# Keep native model routing and per-call selections consistent.
pkgs.runCommand "check-omp-agent-references"
  {
    nativeBuildInputs = [
      pkgs.yq-go
    ];
  }
  ''
    status=0
    config=${plainSettings}
    yq eval '.modelRoles // {} | keys | .[]' "$config" > "$TMPDIR/roles"
    if [ "$(yq eval '.task // {} | has("agentModelOverrides")' "$config")" != false ]; then
      printf 'per-agent model routing emitted by %s\n' "$config" >&2
      status=1
    fi
    # Built-in Claude and Codex selectors, plus every custom provider the
    # models seed declares (Fable on API credits), as routing names them.
    # Chain keys name models selected by hand, so they stay in the allowlist.
    # A role value is a comma-separated preference list; each entry counts.
    custom=$(yq eval '.providers | keys | map(sub("\.", "\\.")) | join("|")' ${modelsSeed})
    expected=$(PATTERN="^(anthropic/claude-|openai-codex/''${custom:+|(''${custom})/})" yq eval '
      [(.modelRoles[] | split(",") | .[] | sub("^ +"; "") | sub(" +$"; "")),
       (.retry.fallbackChains | keys | .[]), .retry.fallbackChains[][]]
      | map(select(test(strenv(PATTERN))) | split(":")[0])
      | unique | sort | .[]
    ' "$config")
    allowed=$(yq eval '.task.perCallModelAllow | sort | .[]' "$config")
    if [ "$allowed" != "$expected" ]; then
      printf 'per-call model allowlist in %s must match Claude, Codex and models-seed routing selectors without effort suffixes\n' "$config" >&2
      printf 'expected:\n%s\n' "$expected" >&2
      status=1
    fi
    # Configured routes (role values and chain targets) never name Fable or a
    # models-seed provider. This checks configuration, not runtime resolution.
    auto=$(PATTERN="claude-fable''${custom:+|^(''${custom})/}" yq eval '
      [(.modelRoles[] | split(",") | .[] | sub("^ +"; "") | sub(" +$"; "")),
       .retry.fallbackChains[][]]
      | map(select(test(strenv(PATTERN)))) | .[]
    ' "$config")
    if [ -n "$auto" ]; then
      printf 'configured routing in %s names Fable or an API-credit provider:\n%s\n' "$config" "$auto" >&2
      status=1
    fi
    while IFS= read -r role; do
      case "$role" in
        default|smol|slow|plan|task|advisor|tiny|commit|vision|widget|memory|judge) ;;
        *)
          printf 'non-native shared model role %s in %s\n' "$role" "$config" >&2
          status=1
          ;;
      esac
    done < "$TMPDIR/roles"
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      # Concrete provider/model fallback keys are also supported upstream.
      case "$name" in */*) continue ;; esac
      if ! grep -qxF "$name" "$TMPDIR/roles"; then
        printf 'fallback chain %s in %s has no declared modelRoles selector\n' \
          "$name" "$config" >&2
        status=1
      fi
    done < <(yq eval '.retry.fallbackChains // {} | keys | .[]' "$config")
    test "$status" -eq 0

    mkdir "$out"
  ''
