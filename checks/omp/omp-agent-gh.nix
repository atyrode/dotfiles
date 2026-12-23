{ lib, pkgs }:

# The `gh` that omp puts first on its agents' PATH: every call, whatever the
# repository, goes through myParcelle's guard launcher (with the pinned bun and
# the real gh handed over); a missing guard refuses the call instead of running
# the real gh, agents never get the token or a gh login, and git's credential
# helper always works. What the profile's marker names makes every call an
# agent's, marker or not, with no login in reach. The user's routed gh sends
# agent processes the same way, whatever their PATH or environment, and leaves
# the operator's shells on the real gh.
let
  fixtures = import ../lib/omp-fixtures.nix { inherit lib pkgs; };
  inherit (fixtures) configuredStub;
  # The pinned real gh, replaced by one that says so.
  fakeGh = pkgs.writeShellScriptBin "gh" ''
    echo "real $*"
    if [[ -n ''${PRINT_GH_CONFIG:-} ]]; then echo "config=''${GH_CONFIG_DIR-default}"; fi
  '';
  # The system's per-user profiles, as a fixture: where Home Manager puts the guard's marker on dev-01.
  # Resolved at check runtime from a mktemp directory under $TMPDIR so concurrent unsandboxed builds stay isolated.
  profiles = lib.escapeShellArg "$CHECK_OMP_AGENT_GH_PROFILES";
  stub = configuredStub.override {
    gh = fakeGh;
    userProfiles = profiles;
  };
  agentGh = "${stub.agentPath}/libexec/omp-configured/agent-path/gh";
  # What the marker names on dev-01, its synced guard's root read at check runtime.
  agentGuard = stub.ghAgentGuard "\"$CHECK_OMP_AGENT_GH_ROOT\"";
  # The same package with a bun that is not there.
  noBunGh = "${
    (stub.override { bun = pkgs.emptyDirectory; }).agentPath
  }/libexec/omp-configured/agent-path/gh";
  # dev-01's build: the guard must hold, so no marker is no gh.
  strictGh = "${
    (stub.override { ghGuardRequired = true; }).agentPath
  }/libexec/omp-configured/agent-path/gh";
in
pkgs.runCommand "check-omp-agent-gh"
  {
    nativeBuildInputs = [
      pkgs.git
      pkgs.gnugrep
    ];
  }
  (
    ''
      export HOME="$TMPDIR/home"
      export XDG_DATA_HOME="$TMPDIR/data"
      CHECK_OMP_AGENT_GH_PROFILES="$(mktemp -d "$TMPDIR/check-omp-agent-gh-profiles.XXXXXX")"
      export CHECK_OMP_AGENT_GH_PROFILES
      trap 'chmod -R u+rwx "$CHECK_OMP_AGENT_GH_PROFILES" 2>/dev/null || true; rm -rf "$CHECK_OMP_AGENT_GH_PROFILES"' EXIT
      mkdir -p "$HOME" "$TMPDIR/real" "$XDG_DATA_HOME/atyrode/gh-guard/rev-a/scripts/ci/bin"
      # A host without the guard's marker (not dev-01) has no quota policy: the real gh, even with no guard copy.
      expect() { [[ "$1" == "$2" ]] || { printf 'expected: %s\n     got: %s\n' "$2" "$1" >&2; exit 1; }; }
      expect "$(XDG_DATA_HOME="$TMPDIR/missing" ${agentGh} run list)" "real run list"
      expect "$(${agentGh} auth token)" "real auth token"
      # A host built to require the guard has no real gh without the marker, not even for auth.
      status=0
      got=$(${strictGh} auth status 2>"$TMPDIR/err") || status=$?
      expect "$status $got" "75 "
      grep -q "requires the guard's marker" "$TMPDIR/err"
      # dev-01: Home Manager puts the marker, naming the guard's root, in the user's profile; the policy holds from here on.
      marker="$CHECK_OMP_AGENT_GH_PROFILES/$(id -un)/libexec/atyrode/gh-guard-root"
      mkdir -p "$(dirname "$marker")"
      echo "$XDG_DATA_HOME/atyrode/gh-guard" > "$marker"
      ln -s rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"
      guard="$XDG_DATA_HOME/atyrode/gh-guard/current/scripts/ci/bin/gh"
      # A gh on PATH is never taken for the real one.
      cat > "$TMPDIR/real/gh" <<'EOF'
      #!${pkgs.runtimeShell}
      echo "path gh $*"
      EOF
      cat > "$XDG_DATA_HOME/atyrode/gh-guard/rev-a/scripts/ci/bin/gh" <<'EOF'
      #!${pkgs.runtimeShell}
      # The sync lands a new revision while this call runs: the call stays on the revision it started on.
      mkdir -p "$XDG_DATA_HOME/atyrode/gh-guard/rev-b/scripts/ci/bin"
      ln -sfn rev-b "$XDG_DATA_HOME/atyrode/gh-guard/current"
      echo "guard from=$(basename "$(dirname "$(dirname "$(dirname "$(dirname "$0")")")")") real=$MYPARCELLE_REAL_GH bun=$(command -v bun) $*"
      EOF
      chmod +x "$TMPDIR/real/gh" "$XDG_DATA_HOME/atyrode/gh-guard/rev-a/scripts/ci/bin/gh"

      shimdir="$(dirname ${agentGh})"
      agent() { ln -sfn rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"; PATH="$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} "$@"; }
      mkdir -p "$TMPDIR/elsewhere" "$TMPDIR/parcel" "$TMPDIR/other"
      git -C "$TMPDIR/parcel" init -q
      git -C "$TMPDIR/parcel" remote add origin git@github.com:tyrode-dev/myParcelle.git
      git -C "$TMPDIR/other" init -q
      git -C "$TMPDIR/other" remote add origin https://github.com/atyrode/dotfiles.git
      guarded="guard from=rev-a real=${lib.getExe fakeGh} bun=${pkgs.bun}/bin/bun"

      # Every repository spends the one token's quota, so every call is guarded.
      cd "$TMPDIR/parcel"
      expect "$(agent run list)" "$guarded run list"
      expect "$(agent -R atyrode/dotfiles run list)" "$guarded -R atyrode/dotfiles run list"
      expect "$(GH_REPO=atyrode/dotfiles agent run list)" "$guarded run list"
      cd "$TMPDIR/other"
      expect "$(agent api repos/atyrode/dotfiles/actions/runs)" "$guarded api repos/atyrode/dotfiles/actions/runs"
      cd "$TMPDIR/elsewhere"
      expect "$(agent api repos/stencil-hq/ovnfs/releases)" "$guarded api repos/stencil-hq/ovnfs/releases"

      # git authenticates through the real gh; the token itself never reaches an agent, and no other auth command does
      # anything: agents have no login, and the operator's is not theirs to read, change or remove.
      expect "$(agent auth git-credential get)" "real auth git-credential get"
      for command in "auth token" "auth status -t" "auth status --show-token"; do
        # shellcheck disable=SC2086 # the words are the arguments
        agent $command >"$TMPDIR/out" 2>"$TMPDIR/err" && { echo "token read allowed: $command" >&2; exit 1; }
        expect "$(cat "$TMPDIR/out")" ""
        grep -q 'agents never read the GitHub token' "$TMPDIR/err"
      done
      for command in "auth status" "auth login --with-token" "auth logout" "auth setup-git"; do
        # shellcheck disable=SC2086
        agent $command >"$TMPDIR/out" 2>"$TMPDIR/err" && { echo "allowed: $command" >&2; exit 1; }
        expect "$(cat "$TMPDIR/out")" ""
        grep -q 'agents have no gh login' "$TMPDIR/err"
      done

      # A sandbox that moves HOME and every XDG_* directory still goes through the guard the marker names.
      ln -sfn rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"
      expect "$(HOME="$TMPDIR/sandbox" XDG_CONFIG_HOME="$TMPDIR/sandbox/config" XDG_DATA_HOME="$TMPDIR/sandbox/data" PATH="$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} run list)" "$guarded run list"

      # A guard copy that is not there, an unreadable marker or a missing bun refuses the call: never the real gh unguarded.
      cd "$TMPDIR/parcel"
      echo "$TMPDIR/missing" > "$marker"
      status=0
      got=$(PATH="$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} run list 2>"$TMPDIR/err") || status=$?
      expect "$status $got" "75 "
      grep -q 'quota guard is not installed' "$TMPDIR/err"
      echo "$XDG_DATA_HOME/atyrode/gh-guard" > "$marker"
      chmod 000 "$marker"
      status=0
      got=$(PATH="$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} run list 2>"$TMPDIR/err") || status=$?
      expect "$status $got" "75 "
      grep -q "marker is unreadable" "$TMPDIR/err"
      chmod 644 "$marker"
      # A marker the shim cannot see is not an absent one: a broken link, or a directory on its path it cannot enter.
      refused() {
        status=0
        got=$(PATH="$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} run list 2>"$TMPDIR/err") || status=$?
        expect "$status $got" "75 "
        grep -q "$1" "$TMPDIR/err"
      }
      mv "$marker" "$TMPDIR/marker.kept"
      ln -s "$TMPDIR/nowhere" "$marker"
      refused "marker is a broken link"
      rm "$marker"
      mv "$TMPDIR/marker.kept" "$marker"
      chmod 000 "$(dirname "$marker")"
      refused "marker path cannot be entered"
      chmod 755 "$(dirname "$marker")"
      mv "$CHECK_OMP_AGENT_GH_PROFILES/$(id -un)" "$CHECK_OMP_AGENT_GH_PROFILES/kept"
      ln -s "$TMPDIR/nowhere" "$CHECK_OMP_AGENT_GH_PROFILES/$(id -un)"
      refused "marker path has a broken link"
      rm "$CHECK_OMP_AGENT_GH_PROFILES/$(id -un)"
      mv "$CHECK_OMP_AGENT_GH_PROFILES/kept" "$CHECK_OMP_AGENT_GH_PROFILES/$(id -un)"
      status=0
      got=$(ln -sfn rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"; PATH="$(dirname ${noBunGh}):$TMPDIR/real:${pkgs.coreutils}/bin" ${noBunGh} run list 2>/dev/null) || status=$?
      expect "$status $got" "75 "

      # A shim from another omp build in front of this one is no gh to hand over to.
      mkdir -p "$TMPDIR/other-generation/libexec/omp-configured/agent-path"
      cp ${agentGh} "$TMPDIR/other-generation/libexec/omp-configured/agent-path/gh"
      expect "$(PATH="$TMPDIR/other-generation/libexec/omp-configured/agent-path:$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} run list)" "$guarded run list"

      # What the marker names on dev-01: a call with no marker at all (omp's JavaScript kernel, an older chat's shim)
      # reaches the synced guard marked, with a gh configuration that holds no login, whatever the caller had set.
      export CHECK_OMP_AGENT_GH_ROOT="$XDG_DATA_HOME/atyrode/gh-guard"
      mkdir -p "$CHECK_OMP_AGENT_GH_ROOT/rev-env/scripts/ci/bin"
      cat > "$CHECK_OMP_AGENT_GH_ROOT/rev-env/scripts/ci/bin/gh" <<'EOF'
      #!${pkgs.runtimeShell}
      echo "agent=''${OMPCODE:-no} config=''${GH_CONFIG_DIR-default}"
      EOF
      chmod +x "$CHECK_OMP_AGENT_GH_ROOT/rev-env/scripts/ci/bin/gh"
      unmarked() { ln -sfn rev-env "$CHECK_OMP_AGENT_GH_ROOT/current"; env -u OMPCODE -u OMP_BASH_SESSION -u PI_SESSION_ID -u PI_SESSION_FILE PATH="$shimdir:${pkgs.coreutils}/bin" "$@" ${agentGh} run list; }
      echo "${agentGuard}" > "$marker"
      seen=$(unmarked GH_CONFIG_DIR="$HOME/.config/gh")
      config=''${seen#agent=1 config=}
      [[ $seen == "agent=1 config=$config" && -f $config/config.yml && ! -e $config/hosts.yml ]] || { echo "not an agent's call without a login: $seen" >&2; exit 1; }
      # A launcher nested in a guarded call keeps the broker's configuration.
      expect "$(unmarked GH_CONFIG_DIR=/etc/github-agent-broker/gh/tyrode-dev)" "agent=1 config=/etc/github-agent-broker/gh/tyrode-dev"
      # git over HTTPS alone still reads the operator's stored login: the agents' configuration is lifted for it.
      expect "$(PRINT_GH_CONFIG=1 GH_CONFIG_DIR="$config" agent auth git-credential get)" "real auth git-credential get
      config=default"
      ln -sfn rev-gone "$CHECK_OMP_AGENT_GH_ROOT/current"
      status=0
      got=$(PATH="$shimdir:${pkgs.coreutils}/bin" ${agentGh} run list 2>"$TMPDIR/err") || status=$?
      expect "$status $got" "75 "
      grep -q 'quota guard is not installed' "$TMPDIR/err"
      echo "$XDG_DATA_HOME/atyrode/gh-guard" > "$marker"

      # The routed user gh: an agent process (any of omp's markers, or omp itself running its GitHub tool) is guarded even
      # with no launcher on its PATH; the operator's shell runs the real gh.
      routed=${stub.ghRouted}/bin/gh
      for marker in OMP_BASH_SESSION OMPCODE PI_SESSION_ID PI_SESSION_FILE; do
        ln -sfn rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"
        expect "$(env "$marker=x" PATH="${pkgs.coreutils}/bin" "$routed" run list)" "$guarded run list"
      done
    ''
    # omp among the ancestors is read from /proc, which only Linux has (the routed gh is installed only on dev-01).
    + lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
      cp ${pkgs.runtimeShell} "$TMPDIR/omp"
      ln -sfn rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"
      expect "$(PATH="${pkgs.coreutils}/bin" "$TMPDIR/omp" -c "$routed run list; :")" "$guarded run list"
      # A grandchild with a rebuilt environment (omp, then a shell, then gh).
      ln -sfn rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"
      # (the fixture's own variables are all the rebuilt environment keeps).
      expect "$("$TMPDIR/omp" -c "${pkgs.coreutils}/bin/env -i CHECK_OMP_AGENT_GH_PROFILES=$CHECK_OMP_AGENT_GH_PROFILES XDG_DATA_HOME=$XDG_DATA_HOME PATH=${pkgs.coreutils}/bin ${pkgs.runtimeShell} -c '$routed run list; :'; :")" "$guarded run list"
      # The same under omp's shared background process, which has its own name.
      cp ${pkgs.runtimeShell} "$TMPDIR/omp daemon"
      ln -sfn rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"
      expect "$("$TMPDIR/omp daemon" -c "${pkgs.coreutils}/bin/env -i CHECK_OMP_AGENT_GH_PROFILES=$CHECK_OMP_AGENT_GH_PROFILES XDG_DATA_HOME=$XDG_DATA_HOME PATH=${pkgs.coreutils}/bin ${pkgs.runtimeShell} -c '$routed run list; :'; :")" "$guarded run list"
    ''
    + ''
      # No marker, but omp's launcher directory on PATH: omp's JavaScript kernel.
      ln -sfn rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"
      expect "$(PATH="$shimdir:${pkgs.coreutils}/bin" "$routed" run list)" "$guarded run list"
      # The operator's own terminal: none of the three.
      expect "$(PATH="${pkgs.coreutils}/bin" "$routed" run list)" "real run list"
      PATH="${pkgs.coreutils}/bin" ${configuredStub.ghRouted}/bin/gh --version | grep -q '^gh version'
      test -d ${configuredStub.ghRouted}/share/man

      # The usual agent PATH, the launcher first and the routed gh behind it: one admission, one request.
      mkdir -p "$XDG_DATA_HOME/atyrode/gh-guard/rev-pass/scripts/ci/bin"
      cat > "$XDG_DATA_HOME/atyrode/gh-guard/rev-pass/scripts/ci/bin/gh" <<'EOF'
      #!${pkgs.runtimeShell}
      echo admitted >> "$TMPDIR/admits"
      exec "$MYPARCELLE_REAL_GH" "$@"
      EOF
      chmod +x "$XDG_DATA_HOME/atyrode/gh-guard/rev-pass/scripts/ci/bin/gh"
      ln -sfn rev-pass "$XDG_DATA_HOME/atyrode/gh-guard/current"
      expect "$(OMPCODE=1 PATH="$shimdir:$(dirname "$routed"):${pkgs.coreutils}/bin" gh run list)" "real run list"
      expect "$(cat "$TMPDIR/admits")" "admitted"

      # The sync: one revision behind a symlink, an unchanged main is a no-op, a few revisions are kept and the current one never goes.
      export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
      git init -q --bare -b main "$TMPDIR/remote.git"
      git init -q -b main "$TMPDIR/work"
      commit() { echo "$1" > "$TMPDIR/work/marker"; git -C "$TMPDIR/work" add marker; git -C "$TMPDIR/work" commit -q -m "$1"; git -C "$TMPDIR/work" push -q -f "$TMPDIR/remote.git" main; }
      sync() { ${configuredStub.ghGuardSync}/bin/gh-guard-sync "$TMPDIR/sync" "file://$TMPDIR/remote.git"; }
      current() { cat "$TMPDIR/sync/current/marker"; }
      revs() { ls -d "$TMPDIR"/sync/rev-* | wc -l; }
      commit one; sync
      expect "$(current)" one
      sync
      expect "$(revs)" 1
      commit two; sync
      expect "$(current)" two
      commit three; sync; commit four; sync
      expect "$(current)" four
      # Three kept: the current one and two before it.
      expect "$(revs)" 3
      grep -q one "$TMPDIR"/sync/rev-*/marker && { echo "oldest revision kept" >&2; exit 1; }
      # Main moved back to a revision still on disk: it becomes current again and is not the one pruned next.
      git -C "$TMPDIR/work" reset -q --hard HEAD~1
      git -C "$TMPDIR/work" push -q -f "$TMPDIR/remote.git" main
      sync
      expect "$(current)" three
      commit five; sync
      expect "$(current)" five
      test -d "$TMPDIR"/sync/current/

      # A run that systemd cut short leaves gc.pid.lock (and a half-written pack) behind: the next sync clears them instead of
      # failing with exit 128 until someone removes the lock by hand.
      : > "$TMPDIR/sync/objects.git/gc.pid.lock"
      : > "$TMPDIR/sync/objects.git/objects/pack/tmp_pack_stale"
      commit six; sync
      expect "$(current)" six
      test ! -e "$TMPDIR/sync/objects.git/gc.pid.lock"
      test ! -e "$TMPDIR/sync/objects.git/objects/pack/tmp_pack_stale"
      # Maintenance finishes inside the run: with every fetch kept as a pack and one pack allowed, the fetched packs are
      # merged before sync returns, not by a detached gc that the end of the unit would kill.
      export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=fetch.unpackLimit GIT_CONFIG_VALUE_0=1 GIT_CONFIG_KEY_1=gc.autoPackLimit GIT_CONFIG_VALUE_1=1
      commit seven; sync
      commit eight; sync
      commit nine; sync
      unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1
      expect "$(current)" nine
      live=0
      for pack in "$TMPDIR"/sync/objects.git/objects/pack/*.pack; do
        # gc moves unreachable objects (the shallow history it replaced) into a cruft pack, recognisable by its .mtimes.
        [[ -e "''${pack%.pack}.mtimes" ]] || live=$((live + 1))
      done
      expect "$live" 1
      test ! -e "$TMPDIR/sync/objects.git/gc.pid"
      test ! -e "$TMPDIR/sync/objects.git/gc.pid.lock"

      # Only omp's own process tree gets the launcher.
      GH_STUB_LOG="$TMPDIR/gh.path" PATH="$TMPDIR/real:${pkgs.coreutils}/bin" ${configuredStub}/bin/omp --version >/dev/null
      expect "$(cat "$TMPDIR/gh.path")" "${configuredStub.agentPath}/libexec/omp-configured/agent-path/gh"

      mkdir "$out"
    ''
  )
