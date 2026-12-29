{ pkgs }:

let
  plainSeed = ../../pkgs/omp-configured/config/plain-seed.yml;
in
# OMP silently ignores a setting it does not have and reads its default for a
# value it does not accept, so a typo, or a key a pin bump renames, would leave
# a declaration without effect. Every declared setting must be one the pinned
# OMP lists and read back as declared. A record-typed setting (modelRoles,
# retry.fallbackChains) is one key in that list and is compared whole.
pkgs.runCommand "check-omp-seed-readback"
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
    install -m600 ${plainSeed} "$home/.omp/agent/config.yml"
    HOME="$home" XDG_CONFIG_HOME="$home/config" XDG_CACHE_HOME="$home/cache" \
      XDG_DATA_HOME="$home/data" XDG_STATE_HOME="$home/state" \
      timeout 120 ${pkgs.omp}/bin/omp config list --json > "$TMPDIR/listed.json"
    yq -o=json eval . ${plainSeed} > "$TMPDIR/seed.json"
    jq -rn --slurpfile listed "$TMPDIR/listed.json" --slurpfile seed "$TMPDIR/seed.json" '
      $listed[0] as $listed
      | def check($path):
          ($path | join(".")) as $key
          | if $listed | has($key) then
              . as $declared
              | $listed[$key]
              | select((has("value") and .value == $declared) | not)
              | "\($key): declared \($declared | tojson), OMP reads "
                + if has("value") then .value | tojson else "unset" end
            elif type == "object" and length > 0 then
              to_entries[] | .key as $name | .value | check($path + [$name])
            else
              "\($key): OMP has no such setting"
            end;
        $seed[0] | check([])
    ' > "$TMPDIR/problems"
    if [ -s "$TMPDIR/problems" ]; then
      printf 'plain-seed.yml declares settings the pinned OMP does not apply:\n' >&2
      cat "$TMPDIR/problems" >&2
      exit 1
    fi
    mkdir "$out"
  ''
