{ python3, writeShellApplication }:

let
  python = python3.withPackages (ps: [ ps.ruamel-yaml ]);
  name = "omp-settings";
in
(writeShellApplication {
  inherit name;
  text = ''
    # Select the normal OMP profile, not a scoped caller's PI_CODING_AGENT_DIR.
    target="$HOME/.omp/agent/config.yml"
    alternate="$HOME/.omp/agent/config.yaml"
    if [[ ! -e "$target" && ! -L "$target" && ( -e "$alternate" || -L "$alternate" ) ]]; then
      target="$alternate"
    fi
    exec ${python}/bin/python3 ${../apply-settings/apply_settings.py} \
      --target "$target" --settings ${./config/plain-seed.yml} "$@"
  '';
}).overrideAttrs
  { destination = "/libexec/atyrode/${name}"; }
