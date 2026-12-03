{ lib, pkgs }:

# The `gh` that omp puts first on its agents' PATH: myParcelle calls go through
# that repository's guard launcher (with the pinned bun and the real gh handed
# over), every other call and every missing guard runs the real gh unchanged,
# and the operator's own PATH is never touched.
let
  fixtures = import ../lib/omp-fixtures.nix { inherit lib pkgs; };
  inherit (fixtures) configuredStub;
  agentGh = "${configuredStub.agentPath}/libexec/omp-configured/agent-path/gh";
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
    echo "guard real=$MYPARCELLE_REAL_GH bun=$(command -v bun) $*"
    EOF
    chmod +x "$TMPDIR/real/gh" "$XDG_DATA_HOME/atyrode/gh-guard/rev-a/scripts/ci/bin/gh"

    shimdir="$(dirname ${agentGh})"
    agent() { PATH="$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} "$@"; }
    expect() { [[ "$1" == "$2" ]] || { printf 'expected: %s\n     got: %s\n' "$2" "$1" >&2; exit 1; }; }
    mkdir -p "$TMPDIR/elsewhere" "$TMPDIR/parcel" "$TMPDIR/other" "$TMPDIR/lookalike"
    git -C "$TMPDIR/parcel" init -q
    git -C "$TMPDIR/parcel" remote add origin git@github.com:tyrode-dev/myParcelle.git
    git -C "$TMPDIR/other" init -q
    git -C "$TMPDIR/other" remote add origin https://github.com/atyrode/dotfiles.git
    git -C "$TMPDIR/lookalike" init -q
    git -C "$TMPDIR/lookalike" remote add origin https://github.com/tyrode-dev/myParcelle-foo.git
    guarded="guard real=$TMPDIR/real/gh bun=${pkgs.bun}/bin/bun"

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
    cd "$TMPDIR/lookalike"
    expect "$(agent run list)" "real run list"
    cd "$TMPDIR/elsewhere"
    expect "$(GH_REPO=tyrode-dev/myParcelle agent run list)" "$guarded run list"
    expect "$(agent run list)" "real run list"

    # A guard copy that is not there never costs a call, and neither does a missing bun.
    cd "$TMPDIR/parcel"
    expect "$(XDG_DATA_HOME="$TMPDIR/missing" agent run list)" "real run list"

    # A shim from another omp build in front of this one is no gh to hand over to.
    mkdir -p "$TMPDIR/other-generation/libexec/omp-configured/agent-path"
    cp ${agentGh} "$TMPDIR/other-generation/libexec/omp-configured/agent-path/gh"
    expect "$(PATH="$TMPDIR/other-generation/libexec/omp-configured/agent-path:$shimdir:$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} run list)" "$guarded run list"

    # The sync swapping `current` during a call cannot mix revisions: the shim resolves it once.
    expect "$(readlink -f "$guard")" "$XDG_DATA_HOME/atyrode/gh-guard/rev-a/scripts/ci/bin/gh"

    # Only omp's own process tree gets the launcher.
    GH_STUB_LOG="$TMPDIR/gh.path" PATH="$TMPDIR/real:${pkgs.coreutils}/bin" ${configuredStub}/bin/omp --version >/dev/null
    expect "$(cat "$TMPDIR/gh.path")" "${configuredStub.agentPath}/libexec/omp-configured/agent-path/gh"

    mkdir "$out"
  ''
