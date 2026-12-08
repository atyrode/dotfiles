{ lib, pkgs }:

# The `gh` that omp puts first on its agents' PATH: every call, whatever the
# repository, goes through myParcelle's guard launcher (with the pinned bun and
# the real gh handed over); a missing guard refuses the call instead of running
# the real gh, agents never get the token, and git's credential helper always
# works. The user's routed gh sends omp's agent processes the same way, whatever
# their PATH, and leaves the operator's shells on the real gh.
let
  fixtures = import ../lib/omp-fixtures.nix { inherit lib pkgs; };
  inherit (fixtures) configuredStub;
  # The pinned real gh, replaced by one that says so.
  fakeGh = pkgs.writeShellScriptBin "gh" ''echo "real $*"'';
  brokers = "/tmp/check-omp-agent-gh-brokers";
  stub = configuredStub.override {
    gh = fakeGh;
    githubAgentBrokers = brokers;
  };
  # The agents' GitHub App broker: tyrode-dev has a socket, `broken` has one
  # whose broker fails, atyrode has none.
  fakeBroker = pkgs.writeText "fake-github-agent-broker.py" ''
    import os, socket, sys, threading
    from http.server import BaseHTTPRequestHandler
    from socketserver import ThreadingMixIn, UnixStreamServer
    class S(ThreadingMixIn, UnixStreamServer):
        daemon_threads = True
    def handler(owner):
        class H(BaseHTTPRequestHandler):
            def do_GET(self):
                body = {"/token": "tok-org", "/git-token": "push-org"}.get(self.path, "") if owner == "tyrode-dev" else "nope"
                self.send_response(200 if owner == "tyrode-dev" else 502)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body.encode())
            def log_message(self, *_):
                pass
        return H
    servers = [S(os.path.join(sys.argv[1], f"{o}.sock"), handler(o)) for o in ("tyrode-dev", "broken")]
    threading.Thread(target=servers[1].serve_forever, daemon=True).start()
    servers[0].serve_forever()
  '';
  agentGh = "${stub.agentPath}/libexec/omp-configured/agent-path/gh";
  # The same package with a bun that is not there.
  noBunGh = "${
    (stub.override { bun = pkgs.emptyDirectory; }).agentPath
  }/libexec/omp-configured/agent-path/gh";
in
pkgs.runCommand "check-omp-agent-gh"
  {
    nativeBuildInputs = [
      pkgs.git
      pkgs.gnugrep
      pkgs.python3
    ];
  }
  (
    ''
      export HOME="$TMPDIR/home"
      export XDG_DATA_HOME="$TMPDIR/data"
      mkdir -p "$HOME" "$TMPDIR/real" "$XDG_DATA_HOME/atyrode/gh-guard/rev-a/scripts/ci/bin"
      # A host without the guard's sync timer (not dev-01) has no quota policy: the real gh, even with no guard copy.
      expect() { [[ "$1" == "$2" ]] || { printf 'expected: %s\n     got: %s\n' "$2" "$1" >&2; exit 1; }; }
      expect "$(XDG_DATA_HOME="$TMPDIR/missing" ${agentGh} run list)" "real run list"
      expect "$(${agentGh} auth token)" "real auth token"
      # dev-01: Home Manager links the timer, and the policy holds from here on.
      mkdir -p "$HOME/.config/systemd/user"
      touch "$HOME/.config/systemd/user/atyrode-gh-guard-sync.timer"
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
      expect() { [[ "$1" == "$2" ]] || { printf 'expected: %s\n     got: %s\n' "$2" "$1" >&2; exit 1; }; }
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

      # git authenticates through the real gh; the token itself never reaches an agent.
      expect "$(agent auth git-credential get)" "real auth git-credential get"
      expect "$(agent auth status)" "real auth status"
      for read in "auth token" "auth status -t" "auth status --show-token"; do
        # shellcheck disable=SC2086 # the words are the arguments
        agent $read >"$TMPDIR/out" 2>"$TMPDIR/err" && { echo "token read allowed: $read" >&2; exit 1; }
        expect "$(cat "$TMPDIR/out")" ""
        grep -q 'agents never read the GitHub token' "$TMPDIR/err"
      done

      # Where the agents' App has a broker socket for the call's account, the call carries its installation token;
      # elsewhere the operator's login. git gets the App's push token the same way.
      rm -rf ${brokers}
      mkdir -p ${brokers} "$XDG_DATA_HOME/atyrode/gh-guard/rev-token/scripts/ci/bin"
      python3 ${fakeBroker} ${brokers} &
      broker=$!
      for _ in $(seq 100); do [[ -S ${brokers}/broken.sock ]] && break; sleep 0.1; done
      cat > "$XDG_DATA_HOME/atyrode/gh-guard/rev-token/scripts/ci/bin/gh" <<'EOF'
      #!${pkgs.runtimeShell}
      echo "token=''${GH_TOKEN:-none} $*"
      EOF
      chmod +x "$XDG_DATA_HOME/atyrode/gh-guard/rev-token/scripts/ci/bin/gh"
      tokened() { ln -sfn rev-token "$XDG_DATA_HOME/atyrode/gh-guard/current"; PATH="$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} "$@"; }
      cd "$TMPDIR/parcel"
      expect "$(tokened run list)" "token=tok-org run list"
      expect "$(tokened -R atyrode/dotfiles run list)" "token=none -R atyrode/dotfiles run list"
      expect "$(tokened api repos/atyrode/dotfiles/pulls)" "token=none api repos/atyrode/dotfiles/pulls"
      cd "$TMPDIR/other"
      expect "$(tokened run list)" "token=none run list"
      expect "$(tokened --repo=tyrode-dev/myParcelle run list)" "token=tok-org --repo=tyrode-dev/myParcelle run list"
      expect "$(GH_REPO=tyrode-dev/website tokened pr list)" "token=tok-org pr list"
      cd "$TMPDIR/elsewhere"
      expect "$(tokened api /repos/tyrode-dev/myParcelle/actions/runs)" "token=tok-org api /repos/tyrode-dev/myParcelle/actions/runs"
      expect "$(tokened -R https://github.com/tyrode-dev/myParcelle pr view 1)" "token=tok-org -R https://github.com/tyrode-dev/myParcelle pr view 1"
      push=$'protocol=https\nhost=github.com\nusername=x-access-token\npassword=push-org'
      expect "$(printf 'protocol=https\nhost=github.com\npath=tyrode-dev/myParcelle.git\n' | tokened auth git-credential get)" "$push"
      cd "$TMPDIR/parcel"
      expect "$(printf 'protocol=https\nhost=github.com\n' | tokened auth git-credential get)" "$push"
      expect "$(printf 'protocol=https\nhost=gist.github.com\n' | tokened auth git-credential get)" "real auth git-credential get"
      expect "$(printf 'protocol=https\nhost=github.com\n' | tokened auth git-credential store)" "real auth git-credential store"
      cd "$TMPDIR/other"
      expect "$(printf 'protocol=https\nhost=github.com\n' | tokened auth git-credential get)" "real auth git-credential get"
      # A socket whose broker fails ends the call; the operator's login is never the fallback.
      status=0
      got=$(tokened api repos/broken/x 2>"$TMPDIR/err") || status=$?
      expect "$status $got" "75 "
      grep -q 'broker did not answer for broken' "$TMPDIR/err"
      kill "$broker"
      rm -rf ${brokers}

      # A guard copy that is not there, or a missing bun, refuses the call: never the real gh unguarded.
      cd "$TMPDIR/parcel"
      status=0
      got=$(XDG_DATA_HOME="$TMPDIR/missing" PATH="$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} run list 2>"$TMPDIR/err") || status=$?
      expect "$status $got" "75 "
      grep -q 'quota guard is not installed' "$TMPDIR/err"
      status=0
      got=$(ln -sfn rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"; PATH="$(dirname ${noBunGh}):$TMPDIR/real:${pkgs.coreutils}/bin" ${noBunGh} run list 2>/dev/null) || status=$?
      expect "$status $got" "75 "

      # A shim from another omp build in front of this one is no gh to hand over to.
      mkdir -p "$TMPDIR/other-generation/libexec/omp-configured/agent-path"
      cp ${agentGh} "$TMPDIR/other-generation/libexec/omp-configured/agent-path/gh"
      expect "$(PATH="$TMPDIR/other-generation/libexec/omp-configured/agent-path:$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} run list)" "$guarded run list"

      # The routed user gh: an agent process (any of omp's markers, or omp itself running its GitHub tool) is guarded even
      # with no launcher on its PATH; the operator's shell runs the real gh.
      routed=${stub.ghRouted}/bin/gh
      for marker in OMP_BASH_SESSION OMPCODE PI_SESSION_ID PI_SESSION_FILE; do
        ln -sfn rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"
        expect "$(env "$marker=x" PATH="${pkgs.coreutils}/bin" "$routed" run list)" "$guarded run list"
      done
    ''
    # omp as the caller is read from /proc, which only Linux has (the routed gh is installed only on dev-01).
    + lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
      mkdir -p "$TMPDIR/omp/libexec"
      cp ${pkgs.runtimeShell} "$TMPDIR/omp/libexec/omp"
      ln -sfn rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"
      expect "$(PATH="${pkgs.coreutils}/bin" "$TMPDIR/omp/libexec/omp" -c "$routed run list; :")" "$guarded run list"
    ''
    + ''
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

      # Only omp's own process tree gets the launcher.
      GH_STUB_LOG="$TMPDIR/gh.path" PATH="$TMPDIR/real:${pkgs.coreutils}/bin" ${configuredStub}/bin/omp --version >/dev/null
      expect "$(cat "$TMPDIR/gh.path")" "${configuredStub.agentPath}/libexec/omp-configured/agent-path/gh"

      mkdir "$out"
    ''
  )
