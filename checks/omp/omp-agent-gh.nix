{ lib, pkgs }:

# The `gh` that omp puts first on its agents' PATH: myParcelle calls go through
# that repository's guard launcher (with the pinned bun and the real gh handed
# over), every other call and every missing guard runs the real gh unchanged,
# and the operator's own PATH is never touched.
let
  fixtures = import ../lib/omp-fixtures.nix { inherit lib pkgs; };
  inherit (fixtures) configuredStub;
  agentGh = "${configuredStub.agentPath}/libexec/omp-configured/agent-path/gh";
  # The same package with a bun that is not there.
  noBunGh = "${
    (configuredStub.override { bun = pkgs.emptyDirectory; }).agentPath
  }/libexec/omp-configured/agent-path/gh";
in
pkgs.runCommand "check-omp-agent-gh"
  {
    nativeBuildInputs = [
      pkgs.git
      pkgs.gnugrep
    ];
  }
  ''
    export HOME="$TMPDIR/home"
    export XDG_DATA_HOME="$TMPDIR/data"
    mkdir -p "$HOME" "$TMPDIR/real" "$XDG_DATA_HOME/atyrode/gh-guard/rev-a/scripts/ci/bin"
    ln -s rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"
    guard="$XDG_DATA_HOME/atyrode/gh-guard/current/scripts/ci/bin/gh"
    cat > "$TMPDIR/real/gh" <<'EOF'
    #!${pkgs.runtimeShell}
    echo "real $*"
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
    mkdir -p "$TMPDIR/elsewhere" "$TMPDIR/parcel" "$TMPDIR/other" "$TMPDIR/lookalike"
    git -C "$TMPDIR/parcel" init -q
    git -C "$TMPDIR/parcel" remote add origin git@github.com:tyrode-dev/myParcelle.git
    git -C "$TMPDIR/other" init -q
    git -C "$TMPDIR/other" remote add origin https://github.com/atyrode/dotfiles.git
    git -C "$TMPDIR/lookalike" init -q
    git -C "$TMPDIR/lookalike" remote add origin https://github.com/tyrode-dev/myParcelle-foo.git
    guarded="guard from=rev-a real=$TMPDIR/real/gh bun=${pkgs.bun}/bin/bun"

    cd "$TMPDIR/parcel"
    expect "$(agent run list)" "$guarded run list"
    expect "$(agent -R atyrode/dotfiles run list)" "real -R atyrode/dotfiles run list"
    expect "$(GH_REPO=atyrode/dotfiles agent run list)" "real run list"
    expect "$(agent auth git-credential get)" "real auth git-credential get"
    # Text that merely mentions the repository does not make a call about it; the last repository named wins.
    expect "$(agent issue comment 1 --body 'see tyrode-dev/myParcelle' -R atyrode/dotfiles)" "real issue comment 1 --body see tyrode-dev/myParcelle -R atyrode/dotfiles"
    expect "$(agent -R TYRODE-DEV/myparcelle run list)" "$guarded -R TYRODE-DEV/myparcelle run list"
    expect "$(agent -R https://github.com/tyrode-dev/myParcelle run list)" "$guarded -R https://github.com/tyrode-dev/myParcelle run list"
    cd "$TMPDIR/other"
    expect "$(agent run list)" "real run list"
    expect "$(agent -R tyrode-dev/myParcelle run list)" "$guarded -R tyrode-dev/myParcelle run list"
    expect "$(agent api repos/tyrode-dev/myparcelle/actions/runs)" "$guarded api repos/tyrode-dev/myparcelle/actions/runs"
    expect "$(agent issue create --body 'repos/tyrode-dev/myParcelle/x')" "real issue create --body repos/tyrode-dev/myParcelle/x"
    # An API path names its repository whatever GH_REPO says; a repository or URL among the leading words does too.
    expect "$(GH_REPO=atyrode/dotfiles agent api repos/tyrode-dev/myparcelle/actions/runs)" "$guarded api repos/tyrode-dev/myparcelle/actions/runs"
    expect "$(agent repo view tyrode-dev/myParcelle)" "$guarded repo view tyrode-dev/myParcelle"
    expect "$(agent pr view https://github.com/tyrode-dev/myParcelle/pull/7)" "$guarded pr view https://github.com/tyrode-dev/myParcelle/pull/7"
    expect "$(agent api https://api.github.com/repos/tyrode-dev/myParcelle/pulls)" "$guarded api https://api.github.com/repos/tyrode-dev/myParcelle/pulls"
    cd "$TMPDIR/lookalike"
    expect "$(agent run list)" "real run list"
    cd "$TMPDIR/elsewhere"
    expect "$(GH_REPO=tyrode-dev/myParcelle agent run list)" "$guarded run list"
    expect "$(agent run list)" "real run list"

    # A guard copy that is not there never costs a call, and neither does a missing bun.
    cd "$TMPDIR/parcel"
    expect "$(XDG_DATA_HOME="$TMPDIR/missing" PATH="$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} run list)" "real run list"

    # A shim from another omp build in front of this one is no gh to hand over to.
    mkdir -p "$TMPDIR/other-generation/libexec/omp-configured/agent-path"
    cp ${agentGh} "$TMPDIR/other-generation/libexec/omp-configured/agent-path/gh"
    expect "$(PATH="$TMPDIR/other-generation/libexec/omp-configured/agent-path:$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} run list)" "$guarded run list"

    # No bun: the real gh.
    expect "$(ln -sfn rev-a "$XDG_DATA_HOME/atyrode/gh-guard/current"; PATH="$(dirname ${noBunGh}):$TMPDIR/real:${pkgs.coreutils}/bin" ${noBunGh} run list)" "real run list"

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
