# shellcheck shell=bash
# A slot's mint step with the registrar on (modules/nixos/myparcelle-ci-registrar-mint.nix) against a fake registrar
# and a fake `sleep`: what it does for each exit status the registrar command gives, how its failure count and
# wait grow, cap and clear, and that a mint it cannot be sure of is looked up by name and cleaned up.
#
#   bash ci-host-registrar-mint-test.bash MINT_SCRIPT
# The environment names the fakes' state directory: T.
set -euo pipefail
mint=$1
: "${T:?}"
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
  echo "$1" >"$T/mint-rc"
  printf '%s\n' "${2:-$answer}" >"$T/mint-answer"
  status=0
  "$mint" 2 "[]" 2>"$T/err" || status=$?
}
sleeps() { tr '\n' ' ' <"$T/sleeps" 2>/dev/null || true; }
count() { cat "$STATE_DIRECTORY/mint-failures" 2>/dev/null || echo none; }
called() { grep -q -- "^$1" "$T/calls" 2>/dev/null; }
echo '{"runners":[]}' >"$T/find-answer"
: >"$T/sleeps"

# The registrar answers: the files are written, nothing waits, there is no count.
attempt 0
[[ $status == 0 && $(<"$RUNTIME_DIRECTORY/runner-id") == 777 && $(<"$RUNTIME_DIRECTORY/jitconfig") == SklUQ09ORklH ]] || die "a mint did not leave its files"
[[ $(sleeps) == '' && $(count) == none ]] || die "a mint that registered waited or counted"
[[ $(stat -c %a "$RUNTIME_DIRECTORY/runner-id") == 600 ]] || die "runner-id is not 0600"
called 'mint ci-03-2-' || die "the mint was not named for the host and slot: $(cat "$T/calls")"
rm -f "$RUNTIME_DIRECTORY"/runner-id "$RUNTIME_DIRECTORY"/jitconfig

# An unreachable registrar (75: no request made) retries at once: no wait, no count, no lookup.
for _ in 1 2 3; do
  attempt 75
  [[ $status == 1 ]] || die "unreachable exited $status"
done
[[ $(sleeps) == '' && $(count) == none ]] || die "an unreachable registrar was counted or waited for: $(sleeps) $(count)"
! called find || die "an unreachable registrar was asked to look the name up"
[[ ! -e $RUNTIME_DIRECTORY/runner-id ]] || die "files left after a failure"

# A failure that reached the broker: it counts, and waits 5, 10, 20 ... capped at 300 s; every one looks the name up.
for _ in 1 2 3 4 5 6 7 8 9; do
  attempt 1
  [[ $status == 1 ]] || die "a refusal exited $status"
  called find || die "a failed mint did not look its name up"
done
[[ $(sleeps) == '5 10 20 40 80 160 300 300 300 ' ]] || die "waits were: $(sleeps)"
[[ $(count) == 9 ]] || die "the count is $(count), not 9"
grep -q 'failure 9 in a row; the slot waits 300 s' "$T/err" || die "the wait is not reported: $(cat "$T/err")"

# A transport failure that may have reached the broker (124) counts and cleans up what it finds, by name.
: >"$T/sleeps"
echo '{"total_count":2,"runners":[{"id":41,"name":"x"},{"id":42,"name":"x"}]}' >"$T/find-answer"
attempt 124
if [[ $status != 1 ]] || ! called 'find ci-03-2-' || ! called 'delete 41' || ! called 'delete 42'; then die "124 did not clean up: $(cat "$T/calls")"; fi
[[ $(sleeps) == '300 ' && $(count) == 10 ]] || die "124 was not counted and waited for: $(sleeps) $(count)"
echo '{"runners":[]}' >"$T/find-answer"

# A registrar that answers something that is not a registration is a failure too (and cleaned up).
echo '{"runners":[{"id":43}]}' >"$T/find-answer"
attempt 0 '{"runner":{"id":0},"encoded_jit_config":"x y"}'
if [[ $status != 1 ]] || ! called 'delete 43' || [[ $(count) != 11 ]]; then die "a malformed answer was not a failure: $status $(count)"; fi
echo '{"runners":[]}' >"$T/find-answer"

# Success clears the count: the next failure waits 5 s again.
attempt 0
[[ $status == 0 && $(count) == none ]] || die "a mint that registered did not clear the count: $status $(count)"
: >"$T/sleeps"
attempt 1
[[ $(sleeps) == '5 ' && $(count) == 1 ]] || die "after a success the wait restarted at: $(sleeps) $(count)"

# A count that is not a number is not trusted.
echo garbage >"$STATE_DIRECTORY/mint-failures"
: >"$T/sleeps"
attempt 1
[[ $(sleeps) == '5 ' && $(count) == 1 ]] || die "a damaged count was trusted: $(sleeps) $(count)"
echo "ci-host-registrar-mint: ok"
