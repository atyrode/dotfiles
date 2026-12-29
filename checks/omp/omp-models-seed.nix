{ pkgs }:

let
  modelsSeed = ../../pkgs/omp-configured/config/models-seed.yml;
  plainSeed = ../../pkgs/omp-configured/config/plain-seed.yml;
in
# The pinned OMP must accept the declared providers, list every model a role
# value, chain key or chain entry names, and give those of a declared provider
# the bundled model's full thinking ladder: OMP passes over a name it does not
# know, and a schema change on a pin bump would drop the deliberately
# selectable API-credit models silently. Model-selector chains must not form a
# cycle, so a walk from a hand-selected model never returns to it.
pkgs.runCommand "check-omp-models-seed"
  {
    nativeBuildInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.yq-go
    ];
  }
  ''
    home="$TMPDIR/home"
    mkdir -p "$home/.omp/agent"
    cp ${modelsSeed} "$home/.omp/agent/models.yml"
    # OMP lists a built-in provider's models once the provider has a credential.
    # The listing is offline, so a placeholder is enough.
    placeholder=offline-listing-only
    HOME="$home" XDG_CONFIG_HOME="$home/config" XDG_CACHE_HOME="$home/cache" \
      XDG_DATA_HOME="$home/data" XDG_STATE_HOME="$home/state" \
      ANTHROPIC_API_KEY="$placeholder" OPENAI_CODEX_OAUTH_TOKEN="$placeholder" \
      timeout 120 ${pkgs.omp}/bin/omp models --json > "$TMPDIR/models.json"
    {
      yq eval '.modelRoles[] | split(",") | .[] | sub("^ +"; "") | sub(" +$"; "")' ${plainSeed}
      # A chain key without a provider is a role name, not a model.
      yq eval '.retry.fallbackChains | keys | .[] | select(test("/"))' ${plainSeed}
      yq eval '.retry.fallbackChains[][]' ${plainSeed}
    } > "$TMPDIR/entries"
    yq eval '.providers | keys | .[]' ${modelsSeed} > "$TMPDIR/providers"
    yq -o=json eval '.retry.fallbackChains' ${plainSeed} | jq -e '
      with_entries(select(.key | contains("/")) | .value |= map(sub(":.*$"; ""))) as $chains
      | def visit($node; $path):
          if ($path | index([$node])) != null then
            error("fallback chains cycle: \($path + [$node] | join(" -> "))")
          else
            ($chains[$node] // [])[] as $next | visit($next; $path + [$node])
          end;
        [$chains | keys[] as $key | visit($key; [])] | length == 0
    ' >/dev/null
    status=0
    while IFS= read -r entry; do
      # Only a thinking level is cut off, so a misspelled one stays and fails.
      case "''${entry##*:}" in
        off | minimal | low | medium | high | xhigh | max | auto) selector="''${entry%:*}" ;;
        *) selector="$entry" ;;
      esac
      if ! jq -e --arg selector "$selector" 'any(.models[]; .selector == $selector)' \
        "$TMPDIR/models.json" >/dev/null; then
        printf 'model %s is not one the pinned OMP lists\n' "$entry" >&2
        status=1
      elif grep -qxF "''${selector%%/*}" "$TMPDIR/providers" &&
        ! jq -e --arg selector "$selector" '
          any(.models[]; .selector == $selector and (.thinking | index("max")) != null)
        ' "$TMPDIR/models.json" >/dev/null; then
        printf 'model %s has no declared model with a max thinking level\n' "$entry" >&2
        status=1
      fi
    done < "$TMPDIR/entries"
    test "$status" -eq 0
    mkdir "$out"
  ''
