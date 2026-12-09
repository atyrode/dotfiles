# shellcheck shell=bash
# The operator's Discord button against the REAL functions of the controller (extracted from its script): a
# `button-on`/`button-off` request names the cut epoch dev-01 read before the pool state its button was offered for
# and an absolute deadline, and acts only if, under the hold lock every cut transition takes, the epoch, the pool
# state and the deadline all still hold. A console stop then start between dev-01's reading and the request leaves the
# pool in the same state with a new epoch: the stale button never acts on the new pool.
# Usage: wsl-ci-button-test.sh CONTROL_SH HOLD_LIB
set -euo pipefail
control=$1 hold_lib=$2
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root/runtime" "$root/state" "$root/store"

die() {
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}
fail() {
  printf 'ci-burst: %s\n' "$*" >&2
  exit 1
}

# shellcheck disable=SC1090
source "$hold_lib"
# shellcheck disable=SC1090
source <(sed -n '/^hold_lock() {/,/^}/p;/^hold_unlock() {/,/^}/p;/^cut_seq() {/,/^}/p;/^cut_locked() {/,/^}/p;/^button_request() {/,/^}/p;/^button_holds() {/,/^}/p;/^cut_for_stop() {/,/^}/p' "$control")
declare -F hold_lock hold_unlock cut_seq cut_locked button_request button_holds cut_for_stop >/dev/null ||
  die 'a function under test was not found in the controller'

# shellcheck disable=SC2034 # Read by the sourced controller functions.
runtime=$root/runtime
# shellcheck disable=SC2034 # Read by the sourced controller functions.
state=$root/state
# shellcheck disable=SC2034 # Read by the sourced controller functions.
store_dir=$root/store
# shellcheck disable=SC2034 # Read by the sourced controller functions.
apply_marker=$root/store/apply-marker
# shellcheck disable=SC2034 # Read by the sourced controller functions.
WSL_CI_CUT_RULES=/dev/null
# The packet rules are not this test's subject; the epoch the real cut counts is.
nft() { :; }
mountpoint() { :; }
sync() { :; }
cancel_start_blocks() { :; }

later=$(($(date +%s) + 300))
pool() {
  if [[ $1 == on ]]; then printf '3\n' >"$state/on"; else rm -f -- "$state/on"; fi
}
# A console stop (the real cut, counted) or start, as the PC does them.
console() {
  if [[ $1 == off ]]; then
    hold_lock
    cut_locked
    hold_unlock
  fi
  pool "$1"
}
# `button-off` as the dispatcher runs it, in a process of its own: the cut, then the new epoch.
button_off() {
  (
    button_request <<<"$1"
    cut_for_stop button
    # shellcheck disable=SC2154 # Set by the sourced cut_for_stop.
    printf 'epoch %s\n' "$cut_epoch"
  ) >"$root/out" 2>"$root/err"
}
# The check `button-on` makes in turn_on, under the hold lock, before it saves the pool on.
button_on() {
  (
    button_request <<<"$1"
    hold_lock
    button_holds off
    echo admitted
  ) >"$root/out" 2>"$root/err"
}

printf '3\n' >"$runtime/cut-seq"
pool on
button_off "3 $later" || die "a button stop that still held was refused: $(<"$root/err")"
[[ $(<"$root/out") == 'epoch 4' && $(cut_seq) == 4 ]] || die 'the button stop did not cut and report its new epoch'
echo 'PASS: a button stop that still holds cuts the pool and reports the new epoch'

# A button offered at epoch 4 for the pool off. At the console the operator starts then stops it (off again, epoch 5),
# then starts it again (on, epoch 5). Each button for the earlier pool is stale, whatever state it is in now.
pool off
console on
console off
button_on "4 $later" && die 'a stale button started a pool that had been restarted and stopped at the console'
grep -Fxq 'ci-burst: button request is stale' "$root/err" || die 'the stale start was not refused as stale'
console on
button_off "4 $later" && die 'a stale button stopped a pool restarted at the console'
grep -Fxq 'ci-burst: button request is stale' "$root/err" || die 'the stale stop was not refused as stale'
[[ $(cut_seq) == 5 ]] || die 'a refused button stop cut the pool'
echo 'PASS: a console stop then start between the reading and the button leaves the button stale'

button_off "5 $(($(date +%s) - 1))" && die 'an expired button stopped the pool'
grep -Fxq 'ci-burst: button request expired' "$root/err" || die 'the expired request was not refused as expired'
pool off
button_off "5 $later" && die 'a button stop acted on a pool already off'
button_on "5 $later" || die "a button start that still held was refused: $(<"$root/err")"
pool on
button_on "5 $later" && die 'a button start acted on a pool already on'
[[ $(cut_seq) == 5 ]] || die 'a refused button request cut the pool'
echo 'PASS: an expired request, or one for a pool already in the wanted state, is refused and changes nothing'

# The race: a console stop that holds the hold lock while the button waits for it. The button decides only once it
# has the lock, so it sees the stop's new epoch.
pool on
(
  hold_lock
  : >"$root/locked"
  sleep 1
  cut_locked
  hold_unlock
) &
until [[ -e $root/locked ]]; do sleep 0.05; done
button_off "5 $later" && die 'a button decided before a console stop that held the lock acted after it'
wait
grep -Fxq 'ci-burst: button request is stale' "$root/err" || die 'the button did not see the stop it waited for'
[[ $(cut_seq) == 6 ]] || die 'the button cut after the console stop'
echo 'PASS: a button waiting on the hold lock judges the epoch the stop it waited for left'

pool off
for request in '' '6' '6 123' '6 1796764710 x' '-1 1796764710'; do
  button_on "$request" && die "a malformed request was accepted: '$request'"
  grep -Fxq 'ci-burst: button: malformed request' "$root/err" || die "'$request' was not refused as malformed"
done
button_on "6 $later" || die "a well-formed request for the current pool was refused: $(<"$root/err")"
echo 'PASS: a malformed request is refused'
