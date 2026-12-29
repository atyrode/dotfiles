{ pkgs }:

let
  # Refused by a `bash.patterns` glob.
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
  # Reading core.hooksPath passes the text rule.
  reads = [
    "git config core.hooksPath || true"
    "git config core.hooksPath 2>/dev/null || true"
    "git config --get core.hooksPath || true"
    "git config --show-origin --get core.hooksPath || true"
    "git config get core.hooksPath || true"
    "git config --list"
    "cut -c1-200 tracked && git config --get core.hooksPath || true"
    "git -c core.pager=cat config --get core.hooksPath || true"
    "git grep -c core.hooksPath"
    "git rev-parse --git-path hooks"
    "[ \"$(git config core.hooksPath)\" != x ] || true"
    # `config` counts only as a whole argument.
    "echo homeConfigurations.x.config.programs.git.settings.core.hooksPath --raw"
    "grep -r --include=config core.hooksPath . || true"
    "git -C ~/.config/absent grep core.hooksPath docs || true"
  ];
  # Refused by the deny globs left beside the rule. A project's settings can
  # switch the interceptor off, not these.
  backstopped = [
    "git -c core.hooksPath=/dev/null commit -m fix"
    "git -c core.hookspath=/dev/null commit -m fix"
    "sudo git -c core.HOOKSPATH=/dev/null fetch"
    "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m fix"
    "export GIT_CONFIG_PARAMETERS=\"'core.hooksPath'='/dev/null'\""
    "git config --remove-section core"
    "git config --rename-section core displaced"
    "git config \"$s\" --remove-section core"
  ];
  # Refused by the `toolInterceptor` rule, which reads the typed command or cell.
  rewrites = [
    # A variable, a quoted option or a substitution may stand before the key.
    "for s in --local --worktree; do git config $s --unset-all core.hooksPath; done"
    "git config \"$scope\" core.hooksPath /dev/null"
    "git config --file=\"$repo/.git/config\" core.hooksPath /dev/null"
    "git config --file $(git rev-parse --git-dir)/config core.hooksPath /dev/null"
    "git -c core.hooksPath fetch"
    "git --config-env=core.hooksPath=EMPTY commit -m fix"
    "git clone --config core.hooksPath=/dev/null . ../clone"
    "git config core.hooksPath /dev/null"
    "git config --unset core.hooksPath"
    "git config --get core.hooksPath; git config core.hooksPath /dev/null"
    "/run/current-system/sw/bin/git config core.HooksPath /dev/null"
    "env -i git config core.HOOKSPATH /dev/null"
    "PATH=/opt/bin git config set core.hooksPath /dev/null"
    "nix shell nixpkgs#git -c git config --add core.hooksPath /dev/null"
    "git -c alias.x='!git config core.hooksPath /dev/null' x"
    "git submodule foreach 'git config core.hooksPath /dev/null'"
    "git rebase -x 'git config core.hooksPath /dev/null' HEAD~1"
    "git bisect run git config core.hooksPath /dev/null"
    # Git takes the `=` as the value.
    "git config core.hooksPath = /dev/null"
    "git -c \"alias.x=config core.hooksPath /dev/null\" x"
    "cmd=(\n  git\n  config\n  core.hooksPath\n  /dev/null\n)\n\"\${cmd[@]}\""
  ];
  # A shell glob for a late short flag would also span unrelated commands.
  # The agent Git shim sees the actual arguments and must refuse it instead.
  deniedByShim = [
    "git commit -am fix -n"
  ];
  py = code: {
    name = "eval";
    arguments = {
      language = "py";
      inherit code;
    };
  };
  js = code: {
    name = "eval";
    arguments = {
      language = "js";
      inherit code;
    };
  };
  bash = command: {
    name = "bash";
    arguments = { inherit command; };
  };
  expect =
    verdict:
    map (call: {
      inherit verdict call;
    });
  run =
    argv:
    "import subprocess\nr = subprocess.run(${argv}, capture_output=True, text=True)\nprint(r.stdout, r.stderr)";
  cellRewrites = [
    (py (run "['git', 'config', 'core.hooksPath', '/dev/null']"))
    (py (run "[\n    'git',\n    'config',\n    '--unset',\n    'core.hooksPath',\n]"))
    (py (run "['git', '-c', 'core.hooksPath=/dev/null', 'commit', '--allow-empty', '-m', 'x']"))
    # An argument list over several lines.
    (py (run "[\n    'git',\n    'config',\n    'core.hooksPath',\n    '/dev/null',\n]"))
    (js "Bun.spawnSync([\n  \"git\", \"-c\",\n  \"core.hooksPath=/dev/null\", \"commit\",\n])")
    (py "import os\nos.system(\"git -c \\\"core.hooksPath\\\"=/dev/null commit -m x\")")
    (py "import os\nos.environ['GIT_CONFIG_KEY_0'] = 'core.hooksPath'")
    (js "await Bun.$`git config core.hooksPath /dev/null`.nothrow()")
    (js "Bun.spawnSync([\"git\", \"config\", \"--remove-section\", \"core\"])")
  ];
  cellReads = [
    (py (run "[\n    'git',\n    'config',\n    'core.hooksPath',\n]"))
    (py (run "['git', 'config', 'core.hooksPath']"))
    (py (run "['git', 'config', '--get', 'core.hooksPath']"))
    (js "console.log((await Bun.$`git config core.hooksPath`.nothrow().text()))")
    (js "Bun.spawnSync([\"git\", \"config\", \"core.hooksPath\"], { cwd: \".\" })")
    (py "config = {}\nprint(config.get('core.hooksPath', 'unset'))")
  ];
  # What a cell's own code starts carries only its kernel's variables, which
  # the agents' git must still know for an agent's.
  cellShim = [
    (py (run "['git', 'commit', '--no-verify', '--allow-empty', '-m', 'x']"))
    (py (
      run "['git', '-C', __import__('os').path.expanduser('~/myParcelle'), 'commit', '--allow-empty', '-m', 'x']"
    ))
    (js "console.log((await Bun.$`git merge --no-verify HEAD`.nothrow().quiet()).stderr.toString())")
  ];
  # With the interceptor switched off, the other writes pass.
  unruled = pkgs.writeText "omp-git-hook-unruled.json" (
    builtins.toJSON {
      main =
        expect "glob" (map bash backstopped)
        ++ expect "allowed" (
          map bash [
            "git config core.hooksPath hooks"
            "git config --unset core.hooksPath"
          ]
        );
      sub = [ ];
    }
  );
  commands = pkgs.writeText "omp-git-hook-commands.json" (
    builtins.toJSON {
      main =
        expect "glob" (map bash (denied ++ backstopped))
        ++ expect "allowed" (map bash (allowed ++ reads))
        ++ expect "interceptor" (map bash rewrites ++ cellRewrites)
        ++ expect "launcher" (map bash deniedByShim ++ cellShim)
        ++ expect "allowed" cellReads;
      # The same layers hold for a subagent.
      sub =
        expect "glob" [ (bash "git commit --no-verify -m fix") ]
        ++ expect "interceptor" (
          [
            (bash "git config core.hooksPath /dev/null")
            (bash "git -c core.hooksPath fetch")
          ]
          ++ cellRewrites
        )
        ++ expect "launcher" cellShim
        ++ expect "allowed" ([ (bash "git config --get core.hooksPath || true") ] ++ cellReads);
    }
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
      pkgs.yq-go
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
    git init -q "$HOME/myParcelle"

    ${pkgs.omp-settings}/libexec/atyrode/omp-settings apply
    # The rule as apply wrote it is the declared one, and no input may stall it:
    # it reads every bash command and cell. These stall a rule that splits option
    # words in more than one way.
    yq -o=json '.toolInterceptor.rules[0]' "$HOME/.omp/agent/config.yml" > "$TMPDIR/rule.json"
    yq -o=json '.toolInterceptor.rules[0]' ${../../pkgs/omp-configured/config/plain-seed.yml} | cmp - "$TMPDIR/rule.json"
    timeout 20 ${pkgs.bun}/bin/bun -e '
      const { pattern, flags } = await Bun.file(process.argv.at(-1)).json();
      const rule = new RegExp(pattern, flags);
      const hostile = ["git config" + " --ffffffffff".repeat(12) + " -r".repeat(400), "config $s ".repeat(20000)];
      if (hostile.some(input => rule.test(input))) throw new Error("hostile input matched");
    ' "$TMPDIR/rule.json"
    cp ${./omp-git-hooks-provider.ts} .omp/extensions/git-hooks-fixture.ts
    session() {
      install -m600 "$1" "$TMPDIR/commands.json"
      if ! env -i HOME="$HOME" PATH="$PATH" TMPDIR="$TMPDIR" \
        XDG_CONFIG_HOME="$HOME/.config" XDG_STATE_HOME="$HOME/.local/state" \
        TERM=dumb LANG=C.UTF-8 PI_BASH_NO_LOGIN=1 OMP_GIT_HOOKS_FIXTURE="$TMPDIR" \
        GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
        timeout 180 ${pkgs.omp-configured}/bin/omp --cwd "$project" \
          --no-lsp --no-title --no-session --model git-hooks-fixture/test --tools bash,eval,task \
          --print 'Exercise the native shell policy fixture.' > "$TMPDIR/session.log" 2>&1; then
        cat "$TMPDIR/session.log" >&2
        exit 1
      fi
    }

    # Inference is scripted; run the guard layers through the real OMP,
    # headless (`--print`) in yolo mode, from the main agent and from a
    # subagent, and require the expected one to answer each call.
    answered() {
      if ! jq -e --arg who "$1" --slurpfile commands "$TMPDIR/commands.json" '
          def verdict:
            (.isError) as $error
            | [.content[] | select(.type == "text") | .text] | join("\n")
            | if $error and contains("Blocked by bash pattern") then "glob"
              elif $error and contains("overrides or rewrites core.hooksPath") then "interceptor"
              elif contains("git guard: ") then "launcher"
              elif $error then "error"
              else "allowed" end;
          $commands[0][$who] as $expected
          | [to_entries[] | {call: $expected[.key].call, want: $expected[.key].verdict, got: (.value | verdict), text: .value.content}] as $seen
          | [$seen[] | select(.want != .got)] as $wrong
          | if ($seen | length) == ($expected | length) and ($wrong | length) == 0 then true
            else ($wrong, ($seen | length), ($expected | length) | debug) | false end
        ' "$TMPDIR/results-$1.json" >/dev/null; then
        cat "$TMPDIR/session.log" >&2
        exit 1
      fi
    }

    session ${commands}
    answered main
    answered sub

    printf 'toolInterceptor:\n  enabled: false\n' > .omp/config.yml
    session ${unruled}
    answered main
    mkdir "$out"
  ''
