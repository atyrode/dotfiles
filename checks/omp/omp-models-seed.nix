{ pkgs }:

let
  modelsSeed = ../../pkgs/omp-configured/config/models-seed.yml;
  plainSeed = ../../pkgs/omp-configured/config/plain-seed.yml;
in
# The pinned OMP must accept the declared providers and offer every role,
# chain key and chain entry that names one, with the bundled model's full
# thinking ladder: a schema change on a pin bump would otherwise drop the
# deliberately selectable API-credit models silently. Model-selector chains
# must not form a cycle, so a walk from a hand-selected model never returns to
# it.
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
    HOME="$home" XDG_CONFIG_HOME="$home/config" XDG_CACHE_HOME="$home/cache" \
      XDG_DATA_HOME="$home/data" XDG_STATE_HOME="$home/state" \
      timeout 120 ${pkgs.omp}/bin/omp models --json > "$TMPDIR/models.json"
    {
      yq eval '.modelRoles[] | split(",") | .[] | sub("^ +"; "") | sub(" +$"; "")' ${plainSeed}
      yq eval '.retry.fallbackChains | keys | .[]' ${plainSeed}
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
      selector="''${entry%%:*}"
      grep -qxF "''${selector%%/*}" "$TMPDIR/providers" || continue
      if ! jq -e --arg selector "$selector" '
        any(.models[]; .selector == $selector and (.thinking | index("max")) != null)
      ' "$TMPDIR/models.json" >/dev/null; then
        printf 'model %s has no declared model with a max thinking level\n' "$entry" >&2
        status=1
      fi
    done < "$TMPDIR/entries"
    test "$status" -eq 0
    mkdir "$out"
  ''
