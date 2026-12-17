# shellcheck shell=bash
# A slot's mint step with the registrar on (modules/nixos/myparcelle-ci-registrar-mint.nix) against a fake registrar
# and a fake `sleep`: what it does for each exit status the registrar command gives, how its failure count and
# wait grow, cap and clear, and that a mint it cannot be sure of is looked up by name and cleaned up.
#
#   bash ci-host-registrar-mint-test.bash MINT_SCRIPT
# The environment names the fakes' state directory, T, and the drain flag the step watches, DRAIN_FLAG.
set -euo pipefail
mint=$1
: "${T:?}" "${DRAIN_FLAG:?}"
export RUNTIME_DIRECTORY=$T/run STATE_DIRECTORY=$T/state
mkdir -p "$RUNTIME_DIRECTORY" "$STATE_DIRECTORY"
answer='{"runner":{"id":777},"encoded_jit_config":"SklUQ09ORklH"}'
die() {
  echo "FAIL: $*" >&2
  exit 1
}

# attempt EXIT_OF_MINT [ANSWER]: one start of the step. Sets status, and leaves the fakes' records.
attempt() {
  rm -f "$T/calls"
  : >"$T/sleeps"
  echo "$1" >"$T/mint-rc"
  printf '%s\n' "${2:-$answer}" >"$T/mint-answer"
  status=0
  "$mint" 2 "[]" 2>"$T/err" || status=$?
}
# What the attempt waited in all, in seconds, and in how many steps.
slept() { awk '{ total += $1 } END { print total + 0 }' "$T/sleeps"; }
steps() { wc -l <"$T/sleeps"; }
count() { cat "$STATE_DIRECTORY/mint-failures" 2>/dev/null || echo none; }
called() { grep -q -- "^$1" "$T/calls" 2>/dev/null; }
echo '{"runners":[]}' >"$T/find-answer"
: >"$T/sleeps"

# The registrar answers: the files are written, nothing waits, there is no count.
attempt 0
[[ $status == 0 && $(<"$RUNTIME_DIRECTORY/runner-id") == 777 && $(<"$RUNTIME_DIRECTORY/jitconfig") == SklUQ09ORklH ]] || die "a mint did not leave its files"
[[ $(slept) == 0 && $(count) == none ]] || die "a mint that registered waited or counted"
[[ $(stat -c %a "$RUNTIME_DIRECTORY/runner-id") == 600 ]] || die "runner-id is not 0600"
called 'mint ci-03-2-' || die "the mint was not named for the host and slot: $(cat "$T/calls")"
rm -f "$RUNTIME_DIRECTORY"/runner-id "$RUNTIME_DIRECTORY"/jitconfig

# A slot that may register release-first (a label list as its second argument) asks the helper: `release` makes the
# name `<host>-<slot>-rf-<epoch>`, `normal` (or any other answer) the plain one; a slot that may not (`-`) never asks.
rm -f "$T/decides"
echo release >"$T/decide-answer"
attempt 0
called 'mint ci-03-2-rf-[0-9]\{10\}$' || die "a release-first mint was not named -rf-: $(cat "$T/calls")"
[[ $(<"$T/decides") == 'decide 2' ]] || die "the helper was not asked for the slot: $(cat "$T/decides")"
rm -f "$RUNTIME_DIRECTORY"/runner-id "$RUNTIME_DIRECTORY"/jitconfig
echo normal >"$T/decide-answer"
attempt 0
called 'mint ci-03-2-[0-9]\{10\}$' || die "a mint the helper kept normal was not named plainly: $(cat "$T/calls")"
rm -f "$RUNTIME_DIRECTORY"/runner-id "$RUNTIME_DIRECTORY"/jitconfig
echo release >"$T/decide-answer"
rm -f "$T/decides" "$T/calls"
echo 0 >"$T/mint-rc"
printf '%s\n' "$answer" >"$T/mint-answer"
"$mint" 2 - 2>"$T/err" || die "a mint of a slot that may not release-first failed"
called 'mint ci-03-2-[0-9]\{10\}$' && [[ ! -e $T/decides ]] || die "a slot that may not register release-first asked the helper or was named -rf-"
rm -f "$RUNTIME_DIRECTORY"/runner-id "$RUNTIME_DIRECTORY"/jitconfig "$T/decide-answer"

# An unreachable registrar (75: no request made) retries at once: no wait, no count, no lookup.
for _ in 1 2 3; do
  attempt 75
  [[ $status == 1 ]] || die "unreachable exited $status"
done
[[ $(slept) == 0 && $(count) == none ]] || die "an unreachable registrar was counted or waited for: $(slept) $(count)"
! called find || die "an unreachable registrar was asked to look the name up"
[[ ! -e $RUNTIME_DIRECTORY/runner-id ]] || die "files left after a failure"

# A failure that reached the broker: it counts, and waits 5, 10, 20 ... capped at 300 s, in steps of 5 s;
# every one looks the name up.
waits=''
for _ in 1 2 3 4 5 6 7 8 9; do
  attempt 1
  [[ $status == 1 ]] || die "a refusal exited $status"
  called find || die "a failed mint did not look its name up"
  waits+="$(slept) "
done
[[ $waits == '5 10 20 40 80 160 300 300 300 ' ]] || die "waits were: $waits"
[[ $(steps) == 60 ]] || die "a 300 s wait was taken in $(steps) steps, not 60 of 5 s"
[[ $(count) == 9 ]] || die "the count is $(count), not 9"
grep -q 'failure 9 in a row; the slot waits 300 s' "$T/err" || die "the wait is not reported: $(cat "$T/err")"

# A transport failure that may have reached the broker (124) counts and cleans up what it finds, by name.
: >"$T/sleeps"
echo '{"total_count":2,"runners":[{"id":41,"name":"x"},{"id":42,"name":"x"}]}' >"$T/find-answer"
attempt 124
if [[ $status != 1 ]] || ! called 'find ci-03-2-' || ! called 'delete 41' || ! called 'delete 42'; then die "124 did not clean up: $(cat "$T/calls")"; fi
[[ $(slept) == 300 && $(count) == 10 ]] || die "124 was not counted and waited for: $(slept) $(count)"
echo '{"runners":[]}' >"$T/find-answer"

# A registrar that answers something that is not a registration is a failure too (and cleaned up).
echo '{"runners":[{"id":43}]}' >"$T/find-answer"
attempt 0 '{"runner":{"id":0},"encoded_jit_config":"x y"}'
if [[ $status != 1 ]] || ! called 'delete 43' || [[ $(count) != 11 ]]; then die "a malformed answer was not a failure: $status $(count)"; fi
echo '{"runners":[]}' >"$T/find-answer"

# Success clears the count: the next failure waits 5 s again.
attempt 0
[[ $status == 0 && $(count) == none ]] || die "a mint that registered did not clear the count: $status $(count)"
attempt 1
[[ $(slept) == 5 && $(count) == 1 ]] || die "after a success the wait restarted at: $(slept) $(count)"

# A count that is not a number is not trusted.
echo garbage >"$STATE_DIRECTORY/mint-failures"
attempt 1
[[ $(slept) == 5 && $(count) == 1 ]] || die "a damaged count was trusted: $(slept) $(count)"

# The drain flag ends the wait: a slot deep in backoff (a 300 s wait) that finds the flag set exits at once,
# registered nothing, removes nothing, and waits not at all; one that sees it set during the wait stops within a step.
rm -f "$RUNTIME_DIRECTORY"/runner-id "$RUNTIME_DIRECTORY"/jitconfig
echo 20 >"$STATE_DIRECTORY/mint-failures"
touch "$DRAIN_FLAG"
attempt 1
[[ $status == 1 && $(slept) == 0 ]] || die "a flagged slot waited: $status $(slept)"
grep -q 'the drain flag is set' "$T/err" || die "the flag's stop is not reported"
[[ ! -e $RUNTIME_DIRECTORY/runner-id && ! -e $RUNTIME_DIRECTORY/jitconfig ]] || die "files left by a flagged slot"
! called delete || die "a flagged slot deleted something it had no reason to"
rm -f "$DRAIN_FLAG"
echo 3 >"$T/flag-after"
start=$SECONDS
attempt 1
rm -f "$T/flag-after"
[[ $status == 1 && $(steps) == 3 && $(slept) == 15 && -e $DRAIN_FLAG ]] || die "a flag set mid-wait did not stop it: $status $(steps) steps, $(slept) s"
((SECONDS - start < 60)) || die "a flagged slot took $((SECONDS - start)) s"
rm -f "$DRAIN_FLAG"
echo "ci-host-registrar-mint: ok"
