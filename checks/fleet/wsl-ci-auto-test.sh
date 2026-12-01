# shellcheck shell=bash
# Drives the post-apply attestation (modules/nixos/myparcelle-ci-wsl-auto.sh)
# through each of its outcomes with the real hold library and a fake
# controller: the attestation, drain and restore are stubs that record what
# they saw. Checks the result line, the request, the hold and the pool.
# Usage: wsl-ci-auto-test.sh AUTO_LIB HOLD_LIB REPORT_LIB
set -euo pipefail
auto_lib=$1 hold_lib=$2 report_lib=$3
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT

die() {
  cat "$root/out" >&2 || :
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

# Usage: run CASE [env...]; prints the exit status; output in $root/out.
# FAKE_POOL=on|off, FAKE_HOLD=yes|no, FAKE_ATTEST=pass|fail|keep-hold,
# FAKE_INTEROP=yes|no, FAKE_RECEIPT=current|stale, FAKE_UNIT=yes|no, and
# FAKE_REQUEST=GENERATION (default: the running one).
run() {
  local name=$1 status=0 setting requested=/nix/store/aaaa-nixos-system-wsl-new
  shift
  for setting; do
    if [[ $setting == FAKE_REQUEST=* ]]; then requested=${setting#*=}; fi
  done
  rm -rf "$root/store" "$root/calls"
  mkdir -p "$root/store/control"
  : >"$root/lease"
  printf '%s\n' "$requested" >"$root/store/attest-request"
  # shellcheck disable=SC2016 # The child shell expands its own script.
  env "$@" ROOT="$root" AUTO_LIB="$auto_lib" HOLD_LIB="$hold_lib" REPORT_LIB="$report_lib" bash -euo pipefail -c '
    prefix=myparcelle-ci-wsl
    store_dir=$ROOT/store
    state=$store_dir/control
    store=$store_dir/jobs.img
    hold=$store_dir/operator-hold
    activation_lease=$ROOT/lease
    calls=$ROOT/calls
    source "$HOLD_LIB"
    source "$REPORT_LIB"
    source "$AUTO_LIB"
    fail() { printf "ci-burst: %s\n" "$*" >&2; exit 1; }
    sleep() { :; }
    readlink() { printf "%s\n" /nix/store/aaaa-nixos-system-wsl-new; }
    systemctl() {
      case "$*" in
        "show -p InvocationID --value myparcelle-ci-wsl-attest-auto.service")
          if [[ ${FAKE_UNIT:-yes} == yes ]]; then echo "$INVOCATION_ID"; else echo other; fi ;;
        *) echo "systemctl $*" >>"$calls" ;;
      esac
    }
    windows_interop() { [[ ${FAKE_INTEROP:-yes} == yes ]]; }
    open_state() { :; }
    verify_fingerprint() { echo fingerprint; }
    pool_slots() { echo 3; }
    slot_lock() { :; }
    slot_unlock() { :; }
    burst_status() {
      if [[ -f $ROOT/pool-on ]]; then echo "WSL burst on: 3 active slots; operator hold=no; configured slots=3"
      else echo "WSL burst off: 0 active slots; operator hold=no; configured slots=0"; fi
    }
    turn_off() {
      echo "turn_off $1 hold=$(hold_id "$hold")" >>"$calls"
      rm -f "$ROOT/pool-on" "$state/on"
    }
    turn_on() {
      echo "turn_on hold=$(hold_id "$hold")" >>"$calls"
      [[ ! -f $hold ]]
      touch "$ROOT/pool-on" "$state/on"
      echo "WSL burst on: 3 slots"
    }
    rm -f "$ROOT/pool-on"
    if [[ ${FAKE_POOL:-off} == on ]]; then touch "$ROOT/pool-on" "$state/on" "$store"; fi
    if [[ ${FAKE_RECEIPT:-stale} == current ]]; then touch "$store"; echo "fingerprint 3" >"$state/verified"; fi
    if [[ ${FAKE_HOLD:-no} == yes ]]; then printf "operator\n" >"$hold"; fi
    WSL_CI_ATTEST=$ROOT/attest
    cat >"$WSL_CI_ATTEST" <<EOF
#!$(command -v bash)
echo "attest \$* hold=\$(cat "$hold" 2>/dev/null || echo absent)" >>"$calls"
case \${FAKE_ATTEST:-pass} in
  pass) rm -f "$hold"; echo "Operator hold released; automatic starts are allowed."; printf "\nOK: three WSL slots attested; burst remains OFF.\n" ;;
  keep-hold) printf "\nOK: three WSL slots attested; burst remains OFF.\n" ;;
  fail)
    rm -f "$hold"
    echo "ci-burst: slot 2 is not clean"
    printf "\nFAIL: WSL CI attestation: installed three-slot attestation (exit 1); do not enable burst.\n"
    exit 1 ;;
esac
EOF
    chmod +x "$WSL_CI_ATTEST"
    INVOCATION_ID=0123456789abcdef attest_auto
  ' >"$root/out" 2>&1 || status=$?
  cp "$root/out" "$root/$name.out"
  printf '%s\n' "$status"
}

result() { cat "$root/store/attest-result"; }
called() { grep -q -- "$1" "$root/calls" 2>/dev/null; }
held() { [[ -s $root/store/operator-hold ]]; }
notice() { cat "$root/store.notice" 2>/dev/null; }
request() { [[ -s $root/store/attest-request ]]; }
generation=/nix/store/aaaa-nixos-system-wsl-new
stamp='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z'

status=$(run outside FAKE_UNIT=no)
{ [[ $status != 0 ]] && grep -q 'attest-auto runs only as the attest-auto systemd unit' "$root/out" &&
  ! called attest && request; } || die 'ran outside its unit'
echo 'PASS: attest-auto refuses to run outside its own unit invocation'

status=$(run waiting FAKE_INTEROP=no)
{ [[ $status == 0 && $(result) == 'attest: WAITING: no Windows session/WSL interop; will retry at next Windows logon' ]] &&
  ! called attest && ! called turn_off && request && ! held; } || die 'no interop'
[[ $(notice) == *'waiting for a Windows session'* && $(stat -c %a "$root/store.notice") == 644 ]] || die 'no notice while waiting'
echo 'PASS: without Windows interop it fails closed with WAITING, changes nothing and keeps the request'

status=$(run current FAKE_RECEIPT=current)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; receipt unchanged, nothing to re-run" &&
  ! called attest && ! request; } || die 'unchanged receipt'
echo 'PASS: an apply that leaves the receipt valid re-runs nothing'

status=$(run off-pass)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; pool off, as before" &&
  called 'attest --auto hold=absent' && ! called turn_ && ! held && ! request; } || die 'pass with the pool off'
[[ ! -e $root/store.notice ]] || die 'notice kept after a pass'
echo 'PASS: pool off, no hold: attests, keeps the pool off and leaves no hold'

status=$(run on-pass FAKE_POOL=on)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; pool restored on \(3 slots\)" &&
  grep -Eq '^turn_off wait hold=[0-9a-f-]{36}$' "$root/calls" && grep -Eq '^attest --auto hold=[0-9a-f-]{36}$' "$root/calls" &&
  called 'turn_on hold=absent' && ! held && ! request; } || die 'pass with the pool on'
echo 'PASS: pool on: drains under its own hold, attests, and restores the pool on'

status=$(run on-held-pass FAKE_POOL=on FAKE_HOLD=yes)
{ [[ $status == 0 ]] && called 'turn_off wait hold=operator' && called 'attest --auto hold=operator' &&
  result | grep -q 'pool restored on'; } || die 'existing hold replaced'
echo 'PASS: an operator hold present at the start is kept as it is while draining (attestation decides its release)'

status=$(run kept-hold FAKE_POOL=on FAKE_ATTEST=keep-hold)
{ [[ $status == 0 ]] &&
  result | grep -Eqx "attest: PASS at $stamp for $generation; operator hold set or changed during the run is kept; pool stays off" &&
  ! called turn_on && held; } || die 'restored over a kept hold'
echo 'PASS: a hold the attestation kept (set or changed during the run) keeps the pool off'

status=$(run fail FAKE_POOL=on FAKE_ATTEST=fail)
log=$(result | awk -F '; log: ' 'NF == 2 { print $2 }')
{ [[ $status == 0 ]] &&
  result | grep -Eqx "attest: FAIL at $stamp: installed three-slot attestation \(exit 1\): ci-burst: slot 2 is not clean; log: .*/attest-logs/[0-9TZ]+\.log" &&
  [[ -f $log && $(tail -n 1 "$log") == "$(result)" ]] && ! called turn_on && held && ! request; } || die 'failure'
[[ $(notice) == *'attestation after your last apply FAILED'* && $(notice) == *'slot 2 is not clean'* &&
$(notice) == *'sudo ci-burst attest --release-hold'* ]] || die 'no failure notice'
echo 'PASS: a failure leaves the pool off and held, keeps the receipt log and ends it with the result line'

# A request for another generation (an apply superseded by a rollback) is
# dropped without attesting.
status=$(run stale-request FAKE_REQUEST=/nix/store/bbbb-nixos-system-wsl-old)
{ [[ $status == 0 ]] && grep -q '^attest: request for /nix/store/bbbb-nixos-system-wsl-old dropped' "$root/out" &&
  ! called attest && ! request && [[ ! -e $root/store/attest-result ]]; } || die 'stale request'
echo 'PASS: a request for a generation that is no longer running is dropped without attesting'
