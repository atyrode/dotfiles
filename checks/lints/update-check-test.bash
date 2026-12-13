# shellcheck shell=bash
# The update-check command against a fake GitHub: what it prints the first time,
# what it keeps quiet afterwards, what makes a candidate new again, and that
# concurrent sessions cannot both be told. Fixtures live in $FIXTURES; the stub
# `gh` and `omp` are first on PATH.
#   bash update-check-test.bash CHECK_SH FIXTURES
set -euo pipefail
check=$1
export FIXTURES=$2
export HOME="$FIXTURES/home"
export XDG_STATE_HOME="$FIXTURES/state"
ledger="$XDG_STATE_HOME/atyrode/update-check/offered"

expect() { # got want label
  [[ "$1" == "$2" ]] || {
    printf 'FAIL %s\n  expected: %s\n       got: %s\n' "$3" "$2" "$1" >&2
    exit 1
  }
}
reset() {
  rm -rf "$XDG_STATE_HOME" "$FIXTURES/offline" "$FIXTURES/local-omp"
  mkdir -p "$HOME"
  pins omp 1.0.0
  release omp 1.0.0
  release codex 2.0.0
  release ovnfs 3.0.0
  pr '[]'
}
pins() { # name version
  printf '  version = "%s";\n' "$2" >"$FIXTURES/pin-$1"
}
release() { # name version
  local prefix=v
  [[ "$1" != codex ]] || prefix=rust-v
  printf '%s%s\n' "$prefix" "$2" >"$FIXTURES/release-$1"
}
pr() {
  printf '%s\n' "$1" >"$FIXTURES/prs.json"
}
run() { bash "$check" "$@"; }

mkdir -p "$HOME"
pins codex 2.0.0
pins ovnfs 3.0.0

reset
expect "$(run)" "updates: nothing to do" "current pins"
test ! -e "$XDG_STATE_HOME" # a quiet check keeps no state

release omp 1.1.0
expect "$(run)" "omp 1.0.0 -> 1.1.0: atyrode/dotfiles pkgs/omp/default.nix" "first sight"
expect "$(stat -c %a "$XDG_STATE_HOME/atyrode/update-check" "$ledger" | tr '\n' ' ')" "700 600 " "private state"
before=$(cat "$ledger")
case "$(run)" in
  "updates: nothing new"*) ;;
  *)
    echo "FAIL repeat is not 'nothing new'" >&2
    exit 1
    ;;
esac
expect "$(cat "$ledger")" "$before" "repeat keeps the ledger"

# --all neither hides offered candidates nor records anything.
expect "$(run --all)" "omp 1.0.0 -> 1.1.0: atyrode/dotfiles pkgs/omp/default.nix" "--all lists offered"
expect "$(cat "$ledger")" "$before" "--all keeps the ledger"
status=0
run --bogus >/dev/null 2>&1 || status=$?
expect "$status" "2" "unknown option"

# A newer release is a new candidate; the older one is not asked again.
release omp 1.2.0
expect "$(run)" "omp 1.0.0 -> 1.2.0: atyrode/dotfiles pkgs/omp/default.nix" "new release"

# A different pin against the same release is new too.
pins omp 1.1.0
expect "$(run)" "omp 1.1.0 -> 1.2.0: atyrode/dotfiles pkgs/omp/default.nix" "new pin"

# A failed query records nothing, so the question is still owed afterwards.
reset
release omp 1.1.0
touch "$FIXTURES/offline"
status=0
run >/dev/null 2>&1 || status=$?
test "$status" -ne 0
test ! -s "$ledger"
rm "$FIXTURES/offline"
expect "$(run)" "omp 1.0.0 -> 1.1.0: atyrode/dotfiles pkgs/omp/default.nix" "after an outage"

# This machine behind the pin is its own candidate, per local version.
reset
printf '0.9.0\n' >"$FIXTURES/local-omp"
machine="omp 0.9.0 on this machine, dotfiles main pins 1.0.0: activation"
expect "$(run)" "$machine" "machine behind"
expect "$(run | cut -c1-19)" "updates: nothing ne" "machine repeat"
printf '0.9.5\n' >"$FIXTURES/local-omp"
expect "$(run)" "omp 0.9.5 on this machine, dotfiles main pins 1.0.0: activation" "other local version"

# A pending bot pull request is told once per merge state.
reset
pr '[{"url":"https://github.com/atyrode/dotfiles/pull/9","createdAt":"2026-12-13T04:34:41Z","mergeStateStatus":"BLOCKED"}]'
pending="pending https://github.com/atyrode/dotfiles/pull/9 open since 2026-12-13, merge state"
expect "$(run)" "$pending BLOCKED" "pending first"
expect "$(run | cut -c1-19)" "updates: nothing ne" "pending repeat"
pr '[{"url":"https://github.com/atyrode/dotfiles/pull/9","createdAt":"2026-12-13T04:34:41Z","mergeStateStatus":"DIRTY"}]'
expect "$(run)" "$pending DIRTY" "pending state changed"
pr '[{"url":"https://github.com/atyrode/dotfiles/pull/9","createdAt":"2026-12-13T04:34:41Z","mergeStateStatus":"BLOCKED"}]'
expect "$(run | cut -c1-19)" "updates: nothing ne" "state flip back"

# GitHub is still computing a fresh PR's state: nothing to tell yet.
pr '[{"url":"https://github.com/atyrode/dotfiles/pull/10","createdAt":"2026-12-13T04:34:41Z","mergeStateStatus":"UNKNOWN"}]'
expect "$(run)" "updates: nothing to do" "unknown merge state"

# Sessions started together: exactly one is told.
reset
release omp 1.1.0
release codex 2.1.0
for i in 1 2 3 4 5 6 7 8; do
  run >"$FIXTURES/out-$i" 2>&1 &
done
wait
told=$(cat "$FIXTURES"/out-* | grep -c -- '->' || true)
expect "$told" "2" "each candidate told once across concurrent sessions"
expect "$(sort "$ledger" | uniq -d | wc -l | tr -d ' ')" "0" "no duplicate ledger entries"

# A lock left by a dead holder expires.
reset
release omp 1.1.0
mkdir -p "$XDG_STATE_HOME/atyrode/update-check"
chmod 700 "$XDG_STATE_HOME/atyrode/update-check"
ln -s 1000000000 "$XDG_STATE_HOME/atyrode/update-check/lock"
expect "$(run)" "omp 1.0.0 -> 1.1.0: atyrode/dotfiles pkgs/omp/default.nix" "stale lock"
test ! -e "$XDG_STATE_HOME/atyrode/update-check/lock"

# The ledger stays bounded, newest entries kept.
reset
release omp 1.1.0
mkdir -p "$XDG_STATE_HOME/atyrode/update-check"
chmod 700 "$XDG_STATE_HOME/atyrode/update-check"
seq 1 300 | sed 's/^/old /' >"$ledger"
run >/dev/null
expect "$(wc -l <"$ledger" | tr -d ' ')" "200" "bounded ledger"
expect "$(tail -n 1 "$ledger")" "bump omp 1.0.0 1.1.0" "newest kept"

# State that is not a private directory of this user is refused untouched.
reset
release omp 1.1.0
mkdir -p "$XDG_STATE_HOME/atyrode" "$FIXTURES/elsewhere"
ln -s "$FIXTURES/elsewhere" "$XDG_STATE_HOME/atyrode/update-check"
status=0
out=$(run 2>/dev/null) || status=$?
test "$status" -ne 0
expect "$out" "" "refused state prints nothing"
test -z "$(ls -A "$FIXTURES/elsewhere")"
echo "update-check: ok"
