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
    mkdir -p "$HOME" "$TMPDIR/real" "$TMPDIR/guard/scripts/ci/bin"
    cat > "$TMPDIR/real/gh" <<'EOF'
    #!${pkgs.runtimeShell}
    echo "real $*"
    EOF
    cat > "$TMPDIR/guard/scripts/ci/bin/gh" <<'EOF'
    #!${pkgs.runtimeShell}
    echo "guard real=$MYPARCELLE_REAL_GH bun=$(command -v bun) $*"
    EOF
    chmod +x "$TMPDIR/real/gh" "$TMPDIR/guard/scripts/ci/bin/gh"

    agent() { PATH="$(dirname ${agentGh}):$TMPDIR/real:${pkgs.coreutils}/bin" OMP_GH_GUARD_ROOT="$TMPDIR/guard" ${agentGh} "$@"; }
    expect() { [[ "$1" == "$2" ]] || { printf 'expected: %s\n     got: %s\n' "$2" "$1" >&2; exit 1; }; }
    mkdir -p "$TMPDIR/elsewhere" "$TMPDIR/parcel" "$TMPDIR/other"
    git -C "$TMPDIR/parcel" init -q
    git -C "$TMPDIR/parcel" remote add origin git@github.com:tyrode-dev/myParcelle.git
    git -C "$TMPDIR/other" init -q
    git -C "$TMPDIR/other" remote add origin https://github.com/atyrode/dotfiles.git
    guarded="guard real=$TMPDIR/real/gh bun=${pkgs.bun}/bin/bun"

    cd "$TMPDIR/parcel"
    expect "$(agent run list)" "$guarded run list"
    expect "$(agent -R atyrode/dotfiles run list)" "real -R atyrode/dotfiles run list"
    expect "$(GH_REPO=atyrode/dotfiles agent run list)" "real run list"
    expect "$(agent auth git-credential get)" "real auth git-credential get"
    cd "$TMPDIR/other"
    expect "$(agent run list)" "real run list"
    expect "$(agent -R tyrode-dev/myParcelle run list)" "$guarded -R tyrode-dev/myParcelle run list"
    expect "$(agent api repos/tyrode-dev/myParcelle/actions/runs)" "$guarded api repos/tyrode-dev/myParcelle/actions/runs"
    cd "$TMPDIR/elsewhere"
    expect "$(GH_REPO=tyrode-dev/myParcelle agent run list)" "$guarded run list"
    expect "$(agent run list)" "real run list"

    # A guard that is not there (or cannot start) never costs a call.
    cd "$TMPDIR/parcel"
    expect "$(OMP_GH_GUARD_ROOT="$TMPDIR/missing" PATH="$(dirname ${agentGh}):$TMPDIR/real:${pkgs.coreutils}/bin" ${agentGh} run list)" "real run list"

    # Only omp's own process tree gets the launcher; the caller's PATH is
    # otherwise left as it was.
    GH_STUB_LOG="$TMPDIR/gh.path" PATH="$TMPDIR/real:${pkgs.coreutils}/bin" ${configuredStub}/bin/omp --version >/dev/null
    expect "$(cat "$TMPDIR/gh.path")" "${configuredStub.agentPath}/libexec/omp-configured/agent-path/gh"
    expect "$(PATH="$TMPDIR/real" command -v gh)" "$TMPDIR/real/gh"

    mkdir "$out"
  ''
