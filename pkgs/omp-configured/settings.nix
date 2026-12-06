{ python3, writeShellApplication }:

let
  python = python3.withPackages (ps: [ ps.ruamel-yaml ]);
  name = "omp-settings";
in
(writeShellApplication {
  inherit name;
  text = ''
    # Select the normal OMP profile, not a scoped caller's PI_CODING_AGENT_DIR.
    # OMP reads the .yml spelling first and the .yaml one only in its absence.
    profile_file() { # stem
      local target="$HOME/.omp/agent/$1.yml" alternate="$HOME/.omp/agent/$1.yaml"
      if [[ ! -e "$target" && ! -L "$target" && ( -e "$alternate" || -L "$alternate" ) ]]; then
        target="$alternate"
      fi
      printf '%s\n' "$target"
    }
    config="$(profile_file config)"
    models="$(profile_file models)"
    exec ${python}/bin/python3 ${../apply-settings/apply_settings.py} \
      --target "$config" --settings ${./config/plain-seed.yml} \
      --target "$models" --settings ${./config/models-seed.yml} "$@"
  '';
}).overrideAttrs
  { destination = "/libexec/atyrode/${name}"; }
