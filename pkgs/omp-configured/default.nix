{
  bun,
  coreutils,
  curl,
  findutils,
  gh,
  git,
  gnugrep,
  gnutar,
  go,
  gopls,
  lib,
  omp,
  python3,
  runCommand,
  runtimeShell,
  typescript-language-server,
  writeShellApplication,
  # Where modules/nixos/github-agent-broker.nix puts the agents' GitHub App
  # sockets; the checks point it at a fixture.
  githubAgentBrokers ? "/run/github-agent-broker",
  # The accounts it is enrolled for, one per line (none: the file is absent).
  githubAgentEnrolled ? "/etc/github-agent-broker/owners",
}:

let
  # Agent shells only: omp (and so every shell its tools start) gets this
  # directory first on PATH, the operator's own login shell never does. The
  # `gh` in it hands every call to myParcelle's quota-guarded launcher (see
  # ./agent-gh.bash).
  agentPath = runCommand "omp-agent-path" { } ''
    mkdir -p "$out/libexec/omp-configured/agent-path"
    substitute ${./agent-gh.bash} "$out/libexec/omp-configured/agent-path/gh" \
      --subst-var-by bunbin ${bun}/bin \
      --subst-var-by gh ${lib.getExe gh} \
      --subst-var-by readlink ${coreutils}/bin/readlink \
      --subst-var-by curl ${lib.getExe curl} \
      --subst-var-by git ${lib.getExe git} \
      --subst-var-by brokers ${lib.escapeShellArg githubAgentBrokers} \
      --subst-var-by enrolled ${lib.escapeShellArg githubAgentEnrolled} \
      --subst-var-by grep ${gnugrep}/bin/grep \
      --subst-var-by bash ${runtimeShell}
    chmod +x "$out/libexec/omp-configured/agent-path/gh"
    substitute ${./agent-git.bash} "$out/libexec/omp-configured/agent-path/git" \
      --subst-var-by readlink ${coreutils}/bin/readlink \
      --subst-var-by bash ${runtimeShell}
    chmod +x "$out/libexec/omp-configured/agent-path/git"
  '';

  # The user's own `gh` (programs.gh.package where the guard is enabled): an
  # omp agent process goes through the agent launcher above whatever PATH its
  # session started with (a session older than this omp build, a Python
  # script's subprocess); the operator's shells get the real gh.
  ghRouted = runCommand "gh-routed-${lib.getVersion gh}" { meta.mainProgram = "gh"; } ''
    mkdir -p "$out/bin"
    ln -s ${gh}/share "$out/share"
    substitute ${./gh-routed.bash} "$out/bin/gh" \
      --subst-var-by gh ${lib.getExe gh} \
      --subst-var-by agentGh ${agentPath}/libexec/omp-configured/agent-path/gh \
      --subst-var-by readlink ${coreutils}/bin/readlink \
      --subst-var-by bash ${runtimeShell}
    chmod +x "$out/bin/gh"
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
  # Keeps `<root>/current` at the tip of <remote>'s main: immutable per-revision trees (git archive, so no .git and no
  # history) behind a symlink swapped atomically, so a call that starts while main moves reads one whole revision.
  # Run by the atyrode-gh-guard-sync user timer (modules/home/agent-tools/contract.nix) as `gh-guard-sync <root> <remote>`.
  ghGuardSync = writeShellApplication {
    name = "gh-guard-sync";
    runtimeInputs = [
      coreutils
      findutils
      git
      gnugrep
      gnutar
    ];
    text = ''
      root=$1
      remote=$2
      mkdir -p "$root"
      cd "$root"
      git init --bare --quiet objects.git
      # A real ref, so the objects stay in the store and an unchanged main costs no download.
      git --git-dir=objects.git fetch --quiet --depth 1 "$remote" +refs/heads/main:refs/heads/main
      revision="$(git --git-dir=objects.git rev-parse refs/heads/main)"
      if [[ -d "rev-$revision" ]]; then
        touch "rev-$revision"
      else
        scratch="$(mktemp -d "$root/.new.XXXXXX")"
        trap 'rm -rf "$scratch"' EXIT
        git --git-dir=objects.git archive refs/heads/main | tar -x -C "$scratch"
        mv "$scratch" "rev-$revision"
        trap - EXIT
      fi
      ln -sfn "rev-$revision" .current.new
      mv -T .current.new current
      # Keep the newest few, and never the one `current` names: a long call may still be reading the one before.
      # shellcheck disable=SC2012 # the names are rev-<hex>
      ls -dt rev-* | { grep -vxF "$(readlink current)" || true; } | tail -n +3 | xargs -r rm -rf
      git --git-dir=objects.git gc --auto --quiet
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
      inherit
        goplsCommand
        agentPath
        ghGuardSync
        ghRouted
        ;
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
