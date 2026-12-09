# shellcheck shell=bash
# The autoscaler's idle stop against the REAL functions of the controller (extracted from its script):
#  1. `idle-off` keeps a pool the operator started (`on`) and stops one the autoscaler started (`auto-on`) or one
#     with no record (started before the record existed).
#  2. The whole idle stop holds the control lock a start holds, and checks under the hold lock a start saves under:
#     an `on` that saves "manual" while `idle-off` waits is honoured, and no start can run between the check and the
#     stop (the stop itself runs with the control lock still held).
#  3. A start saves who started it: `on` always says manual, even on a pool already on; `auto-on` says auto only for
#     a pool that was off, never over a manual one; a resume or restore keeps what is there.
# Usage: wsl-ci-idle-off-test.sh CONTROL_SH HOLD_LIB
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
source <(sed -n '/^control_lock() {/,/^}/p;/^control_unlock() {/,/^}/p;/^hold_lock() {/,/^}/p;/^hold_unlock() {/,/^}/p;/^cut_seq() {/,/^}/p;/^epoch() {/,/^}/p;/^idle_off() {/,/^}/p' "$control")
declare -F control_lock control_unlock hold_lock hold_unlock cut_seq epoch idle_off >/dev/null ||
  die 'a function under test was not found in the controller'

# shellcheck disable=SC2034 # Read by the sourced controller functions.
runtime=$root/runtime
state=$root/state
# shellcheck disable=SC2034 # Read by the sourced controller functions.
store_dir=$root/store
# shellcheck disable=SC2034 # Read by the sourced controller functions.
apply_marker=$root/store/apply-marker
# The stop's own steps are recorded, not run: this test is about whether they run.
mountpoint() { :; }
sync() { :; }
cut_locked() { echo cut >>"$root/calls"; }
cancel_start_blocks() { :; }
# The stop: recorded, and it must still find the control lock held (a start cannot slip in before it).
turn_off_locked() {
  echo off >>"$root/calls"
  if flock -n "$runtime/control" true; then echo unlocked >>"$root/calls"; fi
  rm -f -- "$state/on"
}

case_off() {
  rm -f -- "$root/calls"
  printf '3\n' >"$state/on"
  if [[ -n $1 ]]; then printf '%s\n' "$1" >"$state/mode"; else rm -f -- "$state/mode"; fi
  # A process of its own, as on the PC: its locks end with it.
  (idle_off) >"$root/out"
}

case_off manual
[[ ! -e $root/calls && -f $state/on ]] || die 'idle-off stopped a pool the operator started'
grep -Fxq 'WSL burst on: kept, started by the operator' "$root/out" || die 'idle-off did not say why it kept the pool'
for mode in auto ''; do
  case_off "$mode"
  [[ $(tr '\n' ' ' <"$root/calls") == 'cut off ' ]] || die "idle-off did not cut then stop a pool with mode '$mode'"
done
echo 'PASS: idle-off keeps a manual pool and stops an automatic or unrecorded one'

# A start (`on`) holds the control lock, then the hold lock while it saves "manual"; idle-off, decided before, waits
# for both and then sees it.
rm -f -- "$root/calls"
printf '3\n' >"$state/on"
printf 'auto\n' >"$state/mode"
(
  control_lock
  : >"$root/locked"
  sleep 1
  hold_lock
  printf 'manual\n' >"$state/mode"
  hold_unlock
  sleep 1
  control_unlock
) &
until [[ -e $root/locked ]]; do sleep 0.05; done
(idle_off) >"$root/out"
wait
[[ ! -e $root/calls ]] || die 'idle-off stopped a pool made manual while it waited for the start'
echo 'PASS: an operator start wins over an idle stop decided before it, and the stop holds the control lock throughout'

# The start's own record, read straight from turn_on: the line that saves the mode and its condition.
# shellcheck disable=SC2016 # The pattern names the controller's literal variables.
record=$(sed -n '/^turn_on() (/,/^)/p' "$control" | grep -A2 'if \[\[ \$mode == on && (\$start_owner == manual || -z \$saved) \]\]; then')
[[ -n $record ]] || die 'turn_on no longer saves who started the pool'
save_mode() {
  # shellcheck disable=SC2034 # Read by the evaluated record.
  local mode=$1 start_owner=$2 saved=$3
  eval "$record"
}
printf 'manual\n' >"$state/mode"
save_mode on auto 3
[[ $(<"$state/mode") == manual ]] || die 'auto-on took over a manual pool'
save_mode on manual 3
[[ $(<"$state/mode") == manual ]] || die 'on of a pool already on did not make it manual'
printf 'auto\n' >"$state/mode"
save_mode on manual 3
[[ $(<"$state/mode") == manual ]] || die 'on did not make an automatic pool manual'
rm -f -- "$state/mode"
save_mode on auto ''
[[ $(<"$state/mode") == auto ]] || die 'auto-on of a stopped pool did not record auto'
save_mode resume auto ''
save_mode restore manual ''
[[ $(<"$state/mode") == auto ]] || die 'a resume or restore changed who started the pool'
echo 'PASS: on is manual, auto-on is automatic only for a stopped pool, resume and restore keep the record'
