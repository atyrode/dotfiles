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

      exec ${lib.getExe omp} "$@"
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
