{
  lib,
  python3,
  writeShellApplication,
  writeText,
  authBrokerUrl ? null,
  includeOmlxModels ? false,
}:

let
  python = python3.withPackages (ps: [ ps.ruamel-yaml ]);
  name = "omp-settings";
  plainSeed =
    if authBrokerUrl == null then
      ./config/plain-seed.yml
    else
      writeText "plain-seed.yml" (
        builtins.readFile ./config/plain-seed.yml
        + ''

          # Fleet authentication broker (modules/shared/omp-auth-broker.nix).
          # Declared on clan hosts so both terminal `omp` and GUI Tern pick up the
          # loopback broker without relying on shell environment variables. The bearer
          # token stays in `~/.omp/auth-broker.token`, never in this file.
          auth:
            broker:
              url: ${authBrokerUrl}
        ''
      );
  omlxProviderYaml = ''
    # Local Apple Silicon MLX inference server (oMLX on loopback). Static catalog
    # entries: OMP and Tern list them without probing port 8000 until selected.
    omlx:
      api: openai-completions
      baseUrl: http://127.0.0.1:8000/v1
      auth: none
      models:
        - id: Qwen3.5-9B-4bit
          name: Qwen 3.5 9B (oMLX local)
          contextWindow: 65536
          maxTokens: 16384
          reasoning: true
          input: [text, image]
        - id: gemma-4-e4b-it-4bit
          name: Gemma 4 E4B (oMLX local)
          contextWindow: 65536
          maxTokens: 16384
          reasoning: true
          input: [text, image]
  '';
  modelsSeed =
    if !includeOmlxModels then
      ./config/models-seed.yml
    else
      writeText "models-seed.yml" (
        builtins.readFile ./config/models-seed.yml
        + "\n"
        + lib.concatMapStringsSep "\n" (line: if line == "" then "" else "  ${line}") (
          lib.splitString "\n" omlxProviderYaml
        )
      );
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
      --target "$config" --settings ${plainSeed} \
      --target "$models" --settings ${modelsSeed} "$@"
  '';
}).overrideAttrs
  { destination = "/libexec/atyrode/${name}"; }
