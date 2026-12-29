{
  bun,
  coreutils,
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
  util-linux,
  writeShellApplication,
  writeTextDir,
  # Where the NixOS Home Manager module installs each user's packages, the guard's
  # marker among them (modules/home/agent-tools/contract.nix). A fixed system path:
  # no environment variable moves it. Checks point it at their own fixture.
  userProfiles ? "/etc/profiles/per-user",
  # Set where the guard must hold (dev-01, lib/configurations.nix): without the
  # marker the agents' gh refuses instead of running the real gh.
  ghGuardRequired ? false,
}:

let
  # A gh configuration with no stored login: what an agent's gh gets where the
  # agents' App signs for them (dev-01).
  agentGhConfig = writeTextDir "config.yml" ''
    version: "1"
    git_protocol: ssh
    prompt: disabled
  '';

  # What the profile's marker names on such a host: the launchers of every omp
  # build, chats opened before this one included, hand their calls to it
  # (./agent-guard.bash). `guardRootWord` is the synced myParcelle guard's root,
  # as the script's shell reads it.
  ghAgentGuard =
    guardRootWord:
    runCommand "gh-agent-guard" { } ''
      mkdir -p "$out/current/scripts/ci/bin"
      substitute ${./agent-guard.bash} "$out/current/scripts/ci/bin/gh" \
        --subst-var-by agentGhConfig ${agentGhConfig} \
        --subst-var-by guardRoot ${lib.escapeShellArg guardRootWord} \
        --subst-var-by readlink ${coreutils}/bin/readlink \
        --subst-var-by bash ${runtimeShell}
      chmod +x "$out/current/scripts/ci/bin/gh"
    '';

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
      --subst-var-by id ${coreutils}/bin/id \
      --subst-var-by userProfiles ${userProfiles} \
      --subst-var-by ghGuardRequired ${lib.boolToString ghGuardRequired} \
      --subst-var-by agentGhConfig ${agentGhConfig} \
      --subst-var-by bash ${runtimeShell}
    chmod +x "$out/libexec/omp-configured/agent-path/gh"
    substitute ${./agent-git.bash} "$out/libexec/omp-configured/agent-path/git" \
      --subst-var-by identity ${./agent-identity.bash} \
      --subst-var-by readlink ${coreutils}/bin/readlink \
      --subst-var-by bash ${runtimeShell}
    chmod +x "$out/libexec/omp-configured/agent-path/git"
  '';

  # The user's own `gh` (programs.gh.package where the guard is enabled): an
  # agent's call goes through the agent launcher above whatever PATH its session
  # started with (a session older than this omp build, a script that resets
  # PATH); the operator's shells get the real gh.
  ghRouted = runCommand "gh-routed-${lib.getVersion gh}" { meta.mainProgram = "gh"; } ''
    mkdir -p "$out/bin"
    ln -s ${gh}/share "$out/share"
    substitute ${./gh-routed.bash} "$out/bin/gh" \
      --subst-var-by gh ${lib.getExe gh} \
      --subst-var-by agentGh ${agentPath}/libexec/omp-configured/agent-path/gh \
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
      util-linux
    ];
    text = ''
      root=$1
      remote=$2
      mkdir -p "$root"
      cd "$root"
      # One sync at a time, so that what is under objects.git belongs to this run alone.
      exec 9>.sync.lock
      flock --wait 300 9
      git init --bare --quiet objects.git
      # Every git process this script starts ends before it does (below), so a lock or a half-written pack still here
      # was left by a run that systemd cut short (a stop or a timeout). A stale gc.pid.lock fails every later run with
      # exit 128 until someone removes it by hand.
      rm -f objects.git/gc.pid.lock
      find objects.git/objects/pack -name 'tmp_pack_*' -delete
      # A real ref, so the objects stay in the store and an unchanged main costs no download. fetch must not start the
      # detached maintenance it runs by default: systemd kills what a finished oneshot leaves in its cgroup, and a
      # gc killed there leaves gc.pid.lock behind. Maintenance runs at the end, in the foreground.
      git --git-dir=objects.git -c maintenance.auto=false -c gc.auto=0 \
        fetch --quiet --depth 1 "$remote" +refs/heads/main:refs/heads/main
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
      git --git-dir=objects.git -c gc.autoDetach=false gc --auto --quiet
    '';
  };

  ompDefault = writeShellApplication {
    name = "omp";
    runtimeInputs = [
      goplsCommand
      # Agents look at screenshots with Pillow from eval and bash.
      (python3.withPackages (ps: [ ps.pillow ]))
      typescript-language-server
    ];
    text = ''
      # PATH for the agents this omp runs; the real gh stays behind it.
      export PATH="${agentPath}/libexec/omp-configured/agent-path:$PATH"

      # The agents commit under their own identity, whatever omp was started with.
      unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL ATYRODE_GIT_COAUTHOR
      ${builtins.readFile ./agent-identity.bash}
      ${lib.optionalString ghGuardRequired ''
        # Where the agents' App signs, no agent process finds the operator's gh login by default.
        export GH_CONFIG_DIR=${agentGhConfig}
      ''}

      # Rank what agents saved on purpose (retain, learn) above the raw chat
      # transcripts kept automatically (0.8); OMP's default of 0.5 buries it.
      export MNEMOPI_TOOL_WEIGHT="''${MNEMOPI_TOOL_WEIGHT:-1.0}"
      if [[ "''${1:-}" == update ]]; then
        printf '%s\n' "OMP is managed by Nix. Update the pinned derivation, then run 'atyrode apply'." >&2
        exit 2
      fi

      # OMP reports its argv0 to the terminal as the command that restores this
      # chat: name this launcher, not the bare binary. Absolute, since a restore
      # runs from the chat's folder.
      self=$0
      [[ $self == /* ]] || self=$PWD/$self
      exec -a "$self" ${lib.getExe omp} "$@"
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
        ghAgentGuard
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
