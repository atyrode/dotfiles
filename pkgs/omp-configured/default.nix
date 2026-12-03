{
  bun,
  coreutils,
  git,
  go,
  gopls,
  lib,
  omp,
  python3,
  runCommand,
  runtimeShell,
  typescript-language-server,
  writeShellApplication,
}:

let
  # Agent shells only: omp (and so every shell its tools start) gets this
  # directory first on PATH, the operator's own login shell never does. The
  # `gh` in it hands myParcelle calls to that repository's quota-guarded
  # launcher (see ./agent-gh.bash) and everything else to the real gh.
  agentPath = runCommand "omp-agent-path" { } ''
    mkdir -p "$out/libexec/omp-configured/agent-path"
    substitute ${./agent-gh.bash} "$out/libexec/omp-configured/agent-path/gh" \
      --subst-var-by bunbin ${bun}/bin \
      --subst-var-by git ${lib.getExe git} \
      --subst-var-by readlink ${coreutils}/bin/readlink \
      --subst-var-by bash ${runtimeShell}
    chmod +x "$out/libexec/omp-configured/agent-path/gh"
  '';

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
      # PATH for the agents this omp runs; the real gh stays behind it.
      export PATH="${agentPath}/libexec/omp-configured/agent-path:$PATH"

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
      inherit goplsCommand agentPath;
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
