{ lib, pkgs }:

# The `git` that omp puts first on its agents' PATH: the operator's checkout
# ($HOME/myParcelle) cannot be changed from an agent shell, a commit or push
# cannot skip its hooks, and everything else (reads, worktrees, other repositories,
# the operator's own shell) is plain git.
let
  fixtures = import ../lib/omp-fixtures.nix { inherit lib pkgs; };
  inherit (fixtures) configuredStub;
  agentGit = "${configuredStub.agentPath}/libexec/omp-configured/agent-path/git";
  skipFlag = "--no-" + "verify";
in
pkgs.runCommand "check-omp-agent-git"
  {
    nativeBuildInputs = [
      pkgs.git
      pkgs.coreutils
    ];
  }
  ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME/myParcelle" "$HOME/myParcelle-wt" "$TMPDIR/other"
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
    git -C "$HOME/myParcelle" init -q -b main
    git -C "$HOME/myParcelle" commit -q --allow-empty -m base
    git -C "$TMPDIR/other" init -q -b main

    shimdir="$(dirname ${agentGit})"
    # An agent shell: omp's bash tool sets OMP_BASH_SESSION.
    agent() { OMP_BASH_SESSION=1 PATH="$shimdir:${pkgs.git}/bin:${pkgs.coreutils}/bin" ${agentGit} "$@"; }
    refused() { if said="$(agent "$@" 2>&1)"; then echo "allowed: git $*" >&2; exit 1; fi; [[ "$said" == "git guard: "* && "$(printf '%s\n' "$said" | wc -l)" == 1 ]] || { echo "not one clear line: $said" >&2; exit 1; }; }
    allowed() { agent "$@" >/dev/null 2>&1 || { echo "refused: git $*" >&2; exit 1; }; }

    cd "$HOME/myParcelle"
    for command in "commit --allow-empty -m x" "reset --hard" "checkout -b x" "switch -c x" "stash" "add ." "rm -r ." "mv a b" "restore ." "clean -fd" "rebase main" "merge main" "pull" "push origin main" "apply x.patch" "cherry-pick HEAD" "worktree remove x"; do
      # shellcheck disable=SC2086
      refused $command
    done
    refused bisect start HEAD HEAD
    refused sparse-checkout set docs
    refused submodule update
    refused branch -m renamed
    refused branch -fm renamed
    refused branch --mov renamed
    allowed submodule --quiet status
    # From a subdirectory, through -C, and with other global options in front.
    mkdir -p sub
    cd sub
    refused add .
    cd "$TMPDIR"
    refused -C "$HOME/myParcelle" commit --allow-empty -m x
    refused -c user.name=x -C "$HOME/myParcelle/sub" -c core.pager=cat reset --hard
    refused --git-dir "$HOME/myParcelle/.git" --work-tree "$HOME/myParcelle" commit --allow-empty -m x
    refused --git-dir="$HOME/myParcelle/.git" --work-tree="$HOME/myParcelle" reset --hard
    refused -C "$HOME/myParcelle" -c alias.ci=commit ci --allow-empty -m x
    allowed -C "$HOME/myParcelle" -c alias.st=status st
    cd "$HOME/myParcelle"
    # Reads, worktree list/add, stash list and fetch-free commands stay allowed there.
    for command in "status" "log -1" "diff" "show HEAD" "worktree list" "stash list" "branch --list" "rev-parse HEAD"; do
      # shellcheck disable=SC2086
      allowed $command
    done
    allowed worktree add "$HOME/myParcelle-wt/one" -b one
    # The worktree is not the operator's checkout: agents may change it, but still not skip hooks.
    cd "$HOME/myParcelle-wt/one"
    allowed commit --allow-empty -m "from a worktree"
    allowed add -A
    allowed -C "$TMPDIR/other" commit --allow-empty -m other
    # Skipping hooks is refused everywhere: the long flag on commit and push (also abbreviated), the short one on commit (bundled too).
    for repo in "$HOME/myParcelle-wt/one" "$TMPDIR/other"; do
      cd "$repo"
      refused commit --allow-empty -m x ${skipFlag}
      refused commit --allow-empty -m x --no-verif
      refused commit --allow-empty -m x -n
      refused commit --allow-empty -nm x
      refused commit --allow-empty -anm x
      refused push ${skipFlag} origin main
      refused -c alias.ci=commit ci --allow-empty -m x ${skipFlag}
    done
    # A message that merely looks like a flag is a message; push -n is a dry run.
    cd "$TMPDIR/other"
    allowed commit --allow-empty -m "-n"
    allowed commit --allow-empty -mn
    allowed commit --allow-empty -m "text" --
    cd "$TMPDIR/other"
    git init -q --bare "$TMPDIR/remote.git"
    git remote add origin "$TMPDIR/remote.git"
    allowed push -n origin main

    # Outside an agent's process tree it is plain git, even in the operator's checkout.
    cd "$HOME/myParcelle"
    env -u OMP_BASH_SESSION -u OMPCODE PATH="$shimdir:${pkgs.git}/bin:${pkgs.coreutils}/bin" ${agentGit} commit -q --allow-empty -m "operator"
    [[ "$(git log -1 --format=%s)" == operator ]]

    # What an eval cell's own code starts has neither marker of a shell, only its kernel's variables.
    cell() { env -u OMP_BASH_SESSION -u OMPCODE "$1" PATH="$shimdir:${pkgs.git}/bin:${pkgs.coreutils}/bin" ${agentGit} "''${@:2}"; }
    for marker in PI_TOUCH_ID=step PI_SESSION_FILE=/session.jsonl PI_ARTIFACTS_DIR=/artifacts PI_TOOL_BRIDGE_URL=http://127.0.0.1:1 PI_TERMINAL_OWNER_PID=1; do
      if cell "$marker" commit --allow-empty -m x 2>/dev/null; then echo "operator's checkout changed with only $marker" >&2; exit 1; fi
      if cell "$marker" -C "$TMPDIR/other" commit --allow-empty -m x ${skipFlag} 2>/dev/null; then echo "hooks skipped with only $marker" >&2; exit 1; fi
      cell "$marker" status >/dev/null
    done
    # omp's own git carries the terminal claim too; its version control environment keeps it plain.
    internal() { env -u OMP_BASH_SESSION -u OMPCODE PI_TERMINAL_OWNER_PID=1 GIT_OPTIONAL_LOCKS=0 SSH_ASKPASS=false "$@" PATH="$shimdir:${pkgs.git}/bin:${pkgs.coreutils}/bin" ${agentGit} -c core.fsmonitor= stash create; }
    internal >/dev/null
    if internal PI_TOUCH_ID=step 2>/dev/null; then echo "a cell passed as omp's own git" >&2; exit 1; fi

    # Reading core.hooksPath passes everywhere, in every form.
    git -C "$TMPDIR/other" config core.hooksPath hooks
    cd "$TMPDIR/other"
    for command in "config core.hooksPath" "config --get core.hooksPath" "config get core.hooksPath" "config --local --get-all core.HOOKSPATH" \
      "config --get-regexp ^core\\.hooks" "config --type path core.hooksPath" "config --type=path --default x core.hooksPath" \
      "config --list" "-c core.hooksPath=/dev/null config --get core.hooksPath"; do
      # shellcheck disable=SC2086
      allowed $command
    done

    # A one-command override skips a gate only where the command's hooks guard a commit or a push.
    for command in commit push merge pull rebase am cherry-pick revert; do
      refused -c core.hooksPath=/dev/null "$command"
    done
    refused -c CORE.HooksPath=/dev/null commit --allow-empty -m x
    refused -c core.hooksPath commit --allow-empty -m x
    refused --config-env=core.hooksPath=HOME commit --allow-empty -m x
    refused --config-env core.hookspath=HOME commit --allow-empty -m x
    refused -c core.hooksPath=/dev/null -c alias.ci=commit ci --allow-empty -m x
    for command in merge pull rebase am; do
      refused "$command" ${skipFlag}
    done
    # The shapes myParcelle's preview and asset scripts use.
    allowed -c core.hooksPath=/dev/null -C "$TMPDIR/other" update-ref refs/preview/x HEAD
    allowed -c core.hooksPath=/dev/null -C "$TMPDIR/other" checkout -q --detach HEAD
    allowed -C "$TMPDIR/other" -c core.hooksPath=/dev/null worktree add -q --detach "$TMPDIR/preview" HEAD
    allowed -c core.hooksPath=/dev/null -C "$TMPDIR/other" fetch -q "$HOME/myParcelle"
    refused clone -c core.hooksPath=/dev/null "$TMPDIR/remote.git" "$TMPDIR/cloned"
    refused clone --config=core.hooksPath=/dev/null "$TMPDIR/remote.git" "$TMPDIR/cloned"
    refused clone -qccore.hooksPath=/dev/null "$TMPDIR/remote.git" "$TMPDIR/cloned"

    # Writing it is refused, except in a throwaway repository: below the temporary directory, with no remote over the
    # network. The build directory stands in for "elsewhere"; where it lies below /tmp there is no elsewhere.
    scratch="$TMPDIR/scratch"
    mkdir -p "$scratch"
    git init -q -b main "$scratch/fixture"
    git -C "$scratch/fixture" commit -q --allow-empty -m base
    throwaway() { TMPDIR="$scratch" agent "$@"; }
    write_refused() { if said="$(throwaway "$@" 2>&1)"; then echo "allowed: git $*" >&2; exit 1; fi; [[ "$said" == "git guard: "* ]] || { echo "not the guard: $said" >&2; exit 1; }; }
    cd "$scratch/fixture"
    throwaway config --local core.hooksPath hooks
    [[ "$(git config core.hooksPath)" == hooks ]]
    throwaway config --unset --local core.hooksPath
    throwaway config set core.hooksPath hooks
    throwaway config -f "$scratch/fixture/.git/config" core.hooksPath hooks
    git remote add local "$TMPDIR/remote.git"
    throwaway config core.hooksPath hooks
    write_refused config --global core.hooksPath hooks
    write_refused config --system core.hooksPath hooks
    write_refused config -f .git/config core.hooksPath hooks
    ln -s "$TMPDIR/other/.git/config" "$scratch/linked-config"
    for url in https://example.invalid/x.git git@example.invalid:x.git ssh://example.invalid/x.git; do
      git remote add net "$url"
      write_refused config core.hooksPath hooks
      git remote remove net
    done
    if [[ "$(readlink -f "$TMPDIR")" != "$(readlink -f /tmp)"/* ]]; then
      write_refused config --file="$scratch/linked-config" core.hooksPath hooks
      write_refused config -f "$TMPDIR/other/.git/config" core.hooksPath hooks
      # A worktree inside the temporary directory writes into its repository outside it.
      git -C "$TMPDIR/other" worktree add -q --detach "$scratch/borrowed" HEAD
      write_refused -C "$scratch/borrowed" config core.hooksPath x
      cd "$TMPDIR/other"
      for command in "config core.hooksPath x" "config --local core.hooksPath x" "config --add core.hooksPath x" \
        "config --unset core.hooksPath" "config --unset-all core.hooksPath" "config --replace-all core.hooksPath x" \
        "config set core.hooksPath x" "config unset core.hooksPath" "config --type=path core.HooksPath x" \
        "config --remove-section core" "config remove-section Core" "config --rename-section core displaced" \
        "config rename-section other core" "-c alias.cfg=config cfg core.hooksPath x"; do
        # shellcheck disable=SC2086
        write_refused $command
      done
    fi

    # Whatever reaches this git commits as the agents' App, unsigned and crediting the operator, also from a process
    # that kept no GIT_* variable (omp's Python kernel); what is set stays.
    export GIT_CONFIG_GLOBAL="$TMPDIR/operator.gitconfig"
    printf '[user]\n\tname = Operator\n\temail = operator@example.invalid\n[commit]\n\tgpgsign = true\n' >"$GIT_CONFIG_GLOBAL"
    bare() { env -u GIT_AUTHOR_NAME -u GIT_AUTHOR_EMAIL -u GIT_COMMITTER_NAME -u GIT_COMMITTER_EMAIL -u GIT_CONFIG_COUNT -u OMP_BASH_SESSION -u OMPCODE PATH="$shimdir:${pkgs.git}/bin:${pkgs.coreutils}/bin" "$@"; }
    cd "$TMPDIR/other"
    bot='tyrode-dev-agents[bot]'
    [[ "$(bare ${agentGit} var GIT_AUTHOR_IDENT)" == "$bot <366742266+$bot@users.noreply.github.com> "* ]]
    [[ "$(bare ${agentGit} var GIT_COMMITTER_IDENT)" == "$bot <"* ]]
    [[ "$(bare ${agentGit} config --bool commit.gpgsign)" == false ]]
    [[ "$(bare env GIT_AUTHOR_NAME=named ${agentGit} var GIT_AUTHOR_IDENT)" == "named <"* ]]
    # A caller's own GIT_CONFIG_* entries are kept beside it.
    [[ "$(bare env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pager GIT_CONFIG_VALUE_0=cat ${agentGit} config --get core.pager)" == cat ]]
    [[ "$(bare env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pager GIT_CONFIG_VALUE_0=cat ${agentGit} config --bool commit.gpgsign)" == false ]]

    mkdir "$out"
  ''
