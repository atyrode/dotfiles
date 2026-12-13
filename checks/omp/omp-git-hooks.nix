{ pkgs }:

let
  denied = [
    "git commit --no-verify -m fix"
    "cd . && git commit -m fix --no-verify"
    "git push --no-verify origin HEAD"
    "git commit --no-veri -m fix"
    "env git merge --no-verify topic"
    "bash -c 'git commit --no-verify'"
    "git -C . commit -n -m fix"
    "git commit -nm fix"
    "git commit -anm fix"
    "git -c core.hooksPath=/dev/null commit -m fix"
    "git -c core.hookspath=/dev/null commit -m fix"
    "git --config-env=core.hooksPath=EMPTY commit -m fix"
    "git config core.hooksPath /dev/null"
    "git config --unset core.hooksPath"
    "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m fix"
    "export GIT_CONFIG_PARAMETERS=\"'core.hooksPath'='/dev/null'\""
    "git config --remove-section core"
    "git config --rename-section core displaced"
    "pkill -0 -x fixture-absent"
    "pkill"
    "killall -0 fixture-absent"
    "killall"
    "/usr/bin/pkill -0 -x fixture-absent"
    "/run/current-system/sw/bin/killall -0 fixture-absent"
    "/nix/store/00000000000000000000000000000000-procps/bin/pkill -0 -x fixture-absent"
    "cd . && pkill -0 -x fixture-absent"
    "echo ready; killall -0 fixture-absent"
    "echo ready\npkill -0 -x fixture-absent"
    "false || pkill -0 -x fixture-absent"
    "echo ready | pkill -0 -x fixture-absent"
    "FOO=1 pkill -0 -x fixture-absent"
    "(pkill -0 -x fixture-absent)"
    "{ pkill -0 -x fixture-absent; }"
    "echo $(pkill -0 -x fixture-absent)"
    # The path rules' `*` spans spaces, so a mention after an absolute-path
    # command is refused too (documented in docs/agent-security.md).
    "/usr/bin/echo /usr/bin/pkill"
    # Wrappers such as sudo, env or bash -c hide the utility from the first
    # word; the rules deliberately do not guess at them.
  ];
  allowed = [
    "echo test --no-verify"
    "git log -n 5 --format=%s"
    "git commit --amend --no-edit"
    "git grep core.hooksPath"
    "git commit --allow-empty -m history && git log -n 1"
    "git rev-parse HEAD && echo --commit && sed -n 1p tracked"
    "git rev-parse HEAD && echo --match-head-commit && sed -n 1p tracked"
    "git commit --allow-empty -m inspect && head -n 1 tracked && find . -name tracked"
    "set -e\ngit commit --allow-empty -m multiline\ntail -n 1 tracked"
    "echo pkill killall"
    "echo /usr/bin/pkill"
    "echo ready; echo killall"
    "echo pkill | cat"
    "printf '%s\\n' 'stop an owned job by its handle, e.g. proc://job-1/kill, never with pkill'"
    "git log --grep pkill --format=%s"
    "grep -c pkill tracked || true"
    "wait"
    "set -e\necho killall\ntail -n 1 tracked"
  ];
  # A shell glob for a late short flag would also span unrelated commands.
  # The agent Git shim sees the actual arguments and must refuse it instead.
  deniedByShim = [
    "git commit -am fix -n"
  ];
  commands = pkgs.writeText "omp-git-hook-commands.json" (
    builtins.toJSON (denied ++ allowed ++ deniedByShim)
  );
in
pkgs.runCommand "check-omp-git-hooks"
  {
    nativeBuildInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gitMinimal
      pkgs.gnused
      pkgs.jq
    ];
  }
  ''
    export HOME="$TMPDIR/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    # The stop-by-name cases must stay inert even if a rule regressed: this
    # sandbox provides neither utility and their arguments select no process.
    for utility in pkill killall; do
      if command -v "$utility" >/dev/null; then
        echo "the fixture must not provide $utility" >&2
        exit 1
      fi
    done
    project="$TMPDIR/project"
    mkdir -p "$HOME" "$TMPDIR/repo"
    cd "$TMPDIR/repo"
    git init -q
    git config user.name Fixture
    git config user.email fixture@example.invalid
    printf '%s\n' core.hooksPath > tracked
    git add tracked
    git commit -qm "fixture setup"

    # The amend control is legitimate in a private worktree, but OMP's
    # independent Git workspace guard refuses it in a main checkout.
    git worktree add -qb hook-fixture "$project"
    cd "$project"
    # Give the late-flag commit a tracked change to commit with -a.
    printf '%s\n' fixture >> tracked
    mkdir -p .omp/extensions

    ${pkgs.omp-settings}/libexec/atyrode/omp-settings apply
    cp ${./omp-git-hooks-provider.ts} .omp/extensions/git-hooks-fixture.ts
    cp ${commands} "$TMPDIR/commands.json"
    if ! env -i HOME="$HOME" PATH="$PATH" TMPDIR="$TMPDIR" \
      XDG_CONFIG_HOME="$HOME/.config" XDG_STATE_HOME="$HOME/.local/state" \
      TERM=dumb LANG=C.UTF-8 PI_BASH_NO_LOGIN=1 OMP_GIT_HOOKS_FIXTURE="$TMPDIR" \
      GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
      timeout 180 ${pkgs.omp-configured}/bin/omp --cwd "$project" \
        --no-lsp --no-title --no-session --model git-hooks-fixture/test --tools bash \
        --print 'Exercise the native shell policy fixture.' > "$TMPDIR/session.log" 2>&1; then
      cat "$TMPDIR/session.log" >&2
      exit 1
    fi

    # Inference is scripted; run both guard layers through the real OMP shell
    # and require the expected diagnostic instead of accepting any tool error.
    if ! jq -e --argjson denied ${toString (builtins.length denied)} \
      --argjson shimStart ${toString (builtins.length denied + builtins.length allowed)} \
      --slurpfile commands ${commands} '
        def outcome: [.content[] | select(.type == "text") | .text] | join("\n");
        length == ($commands[0] | length) and
        (to_entries | all(.[];
          .value.toolCallId == ("git-hooks-" + (.key | tostring)) and
          if .key < $denied then
            (.value | .isError and (outcome | contains("Blocked by bash pattern")))
          elif .key < $shimStart then
            (.value | .isError == false)
          else
            (.value | .isError and
              (outcome | split("\n")[0] ==
                "git guard: git commit without its hooks is not allowed; fix what the hook refuses."))
          end
        ))
      ' "$TMPDIR/results.json" >/dev/null; then
      cat "$TMPDIR/session.log" >&2
      if test -f "$TMPDIR/results.json"; then jq . "$TMPDIR/results.json" >&2; fi
      exit 1
    fi
    mkdir "$out"
  ''
