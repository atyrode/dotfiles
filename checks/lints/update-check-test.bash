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

OMP_LINE() { printf 'omp %s -> %s: atyrode/dotfiles pkgs/omp/default.nix' "$1" "$2"; }
quiet="updates: nothing new (every candidate was already claimed on this machine; --all lists them)"
entry() { # key -> the ledger entry that records it
  printf '%s/key-%s' "$ledger" "$(printf '%s' "$1" | sha256sum | cut -d' ' -f1)"
}
entries() { find "$ledger" -type l | wc -l | tr -d ' '; }

reset
expect "$(run)" "updates: nothing to do" "current pins"
test ! -e "$XDG_STATE_HOME" # a quiet check keeps no state

release omp 1.1.0
expect "$(run)" "$(OMP_LINE 1.0.0 1.1.0)" "first sight"
expect "$(stat -c %a "$XDG_STATE_HOME/atyrode/update-check" "$ledger" | tr '\n' ' ')" "700 700 " "private state"
test -L "$(entry 'bump omp 1.0.0 1.1.0')"
before=$(find "$ledger" -type l | sort)
expect "$(run)" "$quiet" "second session"
expect "$(find "$ledger" -type l | sort)" "$before" "repeat keeps the ledger"

# --all neither hides offered candidates nor records anything.
expect "$(run --all)" "$(OMP_LINE 1.0.0 1.1.0)" "--all lists offered"
expect "$(find "$ledger" -type l | sort)" "$before" "--all keeps the ledger"
status=0
run --bogus >/dev/null 2>&1 || status=$?
expect "$status" "2" "unknown option"

# A newer release is a new candidate; the older one is not asked again.
release omp 1.2.0
expect "$(run)" "$(OMP_LINE 1.0.0 1.2.0)" "new release"
# Going back to a set that was already told stays quiet.
release omp 1.1.0
expect "$(run)" "$quiet" "set told before"

# A different pin against the same release is new too.
pins omp 1.1.0
release omp 1.2.0
expect "$(run)" "$(OMP_LINE 1.1.0 1.2.0)" "new pin"

# A failed query records nothing, so the question is still owed afterwards.
reset
release omp 1.1.0
touch "$FIXTURES/offline"
status=0
run >/dev/null 2>&1 || status=$?
test "$status" -ne 0
test ! -e "$ledger" || test -z "$(ls -A "$ledger")"
rm "$FIXTURES/offline"
expect "$(run)" "$(OMP_LINE 1.0.0 1.1.0)" "after an outage"

# This machine behind the pin is its own candidate, per local version, and an
# unrelated release does not make it be told again.
reset
printf '0.9.0\n' >"$FIXTURES/local-omp"
machine="omp 0.9.0 on this machine, dotfiles main pins 1.0.0: activation"
expect "$(run)" "$machine" "machine behind"
expect "$(run)" "$quiet" "machine repeat"
release codex 2.1.0
expect "$(run)" "codex 2.0.0 -> 2.1.0: atyrode/dotfiles pkgs/codex/default.nix" "other tool released"
printf '0.9.5\n' >"$FIXTURES/local-omp"
expect "$(run)" "omp 0.9.5 on this machine, dotfiles main pins 1.0.0: activation" "other local version"

# A pending bot pull request is told once per merge state.
reset
pr '[{"url":"https://github.com/atyrode/dotfiles/pull/9","createdAt":"2026-12-13T04:34:41Z","mergeStateStatus":"BLOCKED"}]'
pending="pending https://github.com/atyrode/dotfiles/pull/9 open since 2026-12-13, merge state"
expect "$(run)" "$pending BLOCKED" "pending first"
expect "$(run)" "$quiet" "pending repeat"
pr '[{"url":"https://github.com/atyrode/dotfiles/pull/9","createdAt":"2026-12-13T04:34:41Z","mergeStateStatus":"DIRTY"}]'
expect "$(run)" "$pending DIRTY" "pending state changed"
pr '[{"url":"https://github.com/atyrode/dotfiles/pull/9","createdAt":"2026-12-13T04:34:41Z","mergeStateStatus":"BLOCKED"}]'
expect "$(run)" "$quiet" "state flip back"

# GitHub is still computing a fresh PR's state: nothing to tell yet.
pr '[{"url":"https://github.com/atyrode/dotfiles/pull/10","createdAt":"2026-12-13T04:34:41Z","mergeStateStatus":"UNKNOWN"}]'
expect "$(run)" "updates: nothing to do" "unknown merge state"

# Sessions started together: every one succeeds, exactly one tells the whole
# set, and the rest are told it was already claimed.
reset
release omp 1.1.0
release codex 2.1.0
pids=()
for i in 1 2 3 4 5 6 7 8; do
  (run >"$FIXTURES/out-$i" 2>&1) &
  pids+=("$!")
done
for i in "${!pids[@]}"; do
  status=0
  wait "${pids[$i]}" || status=$?
  expect "$status" "0" "concurrent session $((i + 1)) status"
done
both="$(OMP_LINE 1.0.0 1.1.0)
codex 2.0.0 -> 2.1.0: atyrode/dotfiles pkgs/codex/default.nix"
told=0
for i in 1 2 3 4 5 6 7 8; do
  out=$(cat "$FIXTURES/out-$i")
  if [[ "$out" == "$quiet" ]]; then
    continue
  fi
  expect "$out" "$both" "the one session that tells says all of it"
  told=$((told + 1))
done
expect "$told" "1" "sessions that told"
expect "$(entries)" "3" "one round and two candidates recorded"

# Bounded, and never at the cost of what is current: an unresolved candidate
# that is the oldest entry survives 250 newer ones.
reset
printf '0.9.0\n' >"$FIXTURES/local-omp"
release omp 1.1.0
expect "$(run | wc -l | tr -d ' ')" "2" "two candidates"
for key in 'machine omp 0.9.0 1.0.0' 'bump omp 1.0.0 1.1.0'; do
  touch -h -d '2001-01-01 00:00:00' "$(entry "$key")"
done
for i in $(seq 1 250); do
  ln -s "old-$i" "$ledger/key-junk-$i"
done
release omp 1.2.0 # a new set: the machine line is unchanged, the bump is not
expect "$(run)" "$(OMP_LINE 1.0.0 1.2.0)" "new set after junk"
test "$(entries)" -le 203
test -L "$(entry 'machine omp 0.9.0 1.0.0')"
test ! -L "$(entry 'bump omp 1.0.0 1.1.0')"
release omp 1.0.0 # only the unchanged machine line is current, in a new set
expect "$(run)" "$quiet" "unchanged machine line told again"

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
