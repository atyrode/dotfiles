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
  local name=$1 status=0 setting fixture requested=/nix/store/aaaa-nixos-system-wsl-new
  shift
  for setting; do
    if [[ $setting == FAKE_REQUEST=* ]]; then requested=${setting#*=}; fi
  done
  rm -rf "$root/store" "$root/runtime" "$root/calls" "$root/current-manager" "$root/installed"
  mkdir -p "$root/store/control"
  : >"$root/lease"
  printf '%s\n' "$requested" >"$root/store/attest-pending"
  # shellcheck disable=SC2016 # The child shell expands its own script.
  fixture='
    prefix=myparcelle-ci-wsl
    max_slots=3
    store_dir=$ROOT/store
    state=$store_dir/control
    store=$store_dir/jobs.img
    hold=$store_dir/operator-hold
    activation_lease=$ROOT/lease
    runtime=$ROOT/runtime
    if [[ ${FAKE_MANAGER:-current} == handoff ]]; then
      [[ $1 == attest-auto && $INVOCATION_ID == 0123456789abcdef &&
        -s $store_dir/attest-pending && ! -e $runtime/attest-wake ]] || exit 99
      printf "handoff\n" >>"$ROOT/calls"
    fi
    mkdir -p "$runtime"
    if [[ ${FAKE_MANAGER:-current} != handoff ]]; then : >"$runtime/attest-wake"; fi
    rm -f "$runtime/cut-seq"
    touch "$runtime/lifted"
    calls=$ROOT/calls
    WSL_CI_CLI=$ROOT/current-manager
    WSL_CI_AUTO_MANAGER=$ROOT/current-manager
    source "$HOLD_LIB"
    source "$REPORT_LIB"
    source "$AUTO_LIB"
    if [[ ${FAKE_EMPTY_WAKE:-no} == yes ]]; then rm "$auto_request"; fi
    fail() { printf "ci-burst: %s\n" "$*" >&2; exit 1; }
    sleep() {
      echo "sleep $*" >>"$calls"
      # An operator changes the hold while the worker waits for dev-01.
      if [[ ${FAKE_SLEEP_HOLD:-no} == yes ]]; then printf "console\n" >"$hold"; fi
    }
    readlink() {
      if [[ $1 == -e ]]; then printf "%s\n" "$2"
      elif [[ -s $ROOT/installed ]]; then cat "$ROOT/installed"
      else printf "%s\n" /nix/store/aaaa-nixos-system-wsl-new; fi
    }
    systemctl() {
      case "$*" in
        "show -p InvocationID --value myparcelle-ci-wsl-attest-auto.service")
          if [[ ${FAKE_UNIT:-yes} == yes ]]; then echo "$INVOCATION_ID"; else echo other; fi ;;
        *) echo "systemctl $*" >>"$calls" ;;
      esac
    }
    WSL_CI_NETWORKING_MODE=mirrored
    networking_mode_running() { printf "%s\n" "${FAKE_MODE:-mirrored}"; }
    windows_interop() { [[ ${FAKE_INTEROP:-yes} == yes ]]; }
    open_state() { :; }
    verify_fingerprint() {
      local change=${FAKE_REPLACE_DURING_CHECK:-} active
      if [[ -n $change ]]; then
        if grep -Fxq fixture-request "$auto_request"; then
          # Publish after the first snapshot but before restore/acknowledgement.
          active=$(readlink -f /run/current-system)
          case $change in
            record)
              printf "successor\n" >"$hold"
              printf "prior=3\nhold=taken\nholdid=successor\nrecordid=new\n" >"$apply_marker" ;;
            generation)
              active=/nix/store/bbbb-nixos-system-wsl-new
              printf "%s\n" "$active" >"$ROOT/installed" ;;
          esac
          if [[ $change != record ]]; then
            printf "%s\nsuccessor-request\n%s\n" "$active" "$(auto_record_id)" >"$auto_request"
            : >"$auto_wake"
          fi
        else
          printf "successor admission hold=%s\n" "$(hold_id "$hold")" >>"$calls"
        fi
      fi
      echo fingerprint
    }
    pool_slots() {
      if [[ ${FAKE_STOP_ON_READ:-0} == 1 ]]; then echo 1 >"$runtime/cut-seq"; fi
      echo 3
    }
    control_lock() { :; }
    control_unlock() { :; }
    hold_lock() {
      if [[ ${FAKE_REASSERT:-0} == 1 ]]; then
        printf "reasserted\n" >"$hold"
        FAKE_REASSERT=0
      fi
    }
    hold_unlock() {
      if [[ ${FAKE_CUT_BEFORE_ATTEST:-0} == 1 ]]; then
        # Stop had already cut traffic before auto read the old toggle;
        # its local teardown finishes as auto releases admission.
        rm -f "$ROOT/pool-on" "$state/on"
        FAKE_CUT_BEFORE_ATTEST=0
      fi
    }
    cut_seq() { cat "$runtime/cut-seq" 2>/dev/null || echo 0; }
    burst_status() {
      if [[ -f $ROOT/pool-on ]]; then echo "WSL burst on: 3 active slots; operator hold=no; configured slots=3"
      else echo "WSL burst off: 0 active slots; operator hold=no; configured slots=0"; fi
    }
    drain_for_apply() {
      echo "drain_for_apply $1 hold=$(hold_id "$hold")" >>"$calls"
      if [[ ${FAKE_DRAIN_FAIL:-0} == 1 ]]; then fail "slot still running"; fi
      rm -f "$ROOT/pool-on" "$state/on"
      if [[ ${FAKE_INTERRUPT_AFTER_DRAIN:-no} == yes ]]; then kill -KILL "$auto_pid"; fi
    }
    turn_on() (
      exec 9>"$runtime/control"
      flock -n 9 || fail "another toggle/verification is running"
      if [[ ${1:-} == restore ]]; then
        if [[ ${FAKE_TAKEOVER:-no} == yes ]]; then
          # A new console drain runs after PASS, before admission.
          touch "$store"
          apply_drain
          printf "takeover prior=%s\n" "$(marker_field prior)" >>"$calls"
        fi
        restore_authorized "$2" "${3:-}" "${4:-}" "${5:-}" || return 3
        if [[ -f $hold ]]; then
          [[ $(marker_field hold) == taken && $(hold_id "$hold") == "$2" ]] || return 3
          rm -f "$hold"
        fi
      fi
      echo "turn_on hold=$(hold_id "$hold")" >>"$calls"
      [[ ! -f $hold ]]
      rm -f "$apply_marker"
      touch "$ROOT/pool-on" "$state/on"
      echo "WSL burst on: 3 slots"
    )
    rm -f "$ROOT/pool-on"
    if [[ ${FAKE_POOL:-off} == on ]]; then touch "$ROOT/pool-on" "$state/on" "$store"; fi
    if [[ ${FAKE_CUT_BEFORE_ATTEST:-0} == 1 ]]; then
      rm -f "$runtime/lifted"
      echo 1 >"$runtime/cut-seq"
    fi
    if [[ ${FAKE_RECEIPT:-stale} == current ]]; then
      touch "$store"
      echo "fingerprint ${FAKE_SLOTS:-3}" >"$state/verified"
    fi
    if [[ ${FAKE_HOLD:-no} == yes ]]; then printf "operator\n" >"$hold"; fi
    if [[ -n ${FAKE_MARKER:-} ]]; then tr , "\n" <<<"$FAKE_MARKER,recordid=old" >"$apply_marker"; fi
    if [[ ${FAKE_MANAGER:-current} != handoff && -s $auto_request ]]; then
      requested=$(<"$auto_request")
      printf "%s\nfixture-request\n%s\n" "$requested" "$(auto_record_id)" >"$auto_request"
    fi
    if [[ -n ${FAKE_CALL:-} ]]; then touch "$store"; fi
    if [[ ${FAKE_LEASE_HELD:-} == 1 ]]; then exec 5<"$activation_lease"; flock -s 5; fi
    WSL_CI_ATTEST=$ROOT/attest
    cat >"$WSL_CI_ATTEST" <<EOF
#!$(command -v bash)
nonce=\$(cat "$hold" 2>/dev/null || echo absent)
echo "attest \$* owned=\${WSL_CI_ATTEST_OWNED_HOLD:-} hold=\$nonce" >>"$calls"
if [[ \${FAKE_ATTEST:-} == unreachable || ( \${FAKE_ATTEST:-} == unreachable-once && ! -e "$runtime/reached" ) ]]; then
  touch "$runtime/reached"
  echo "ci-burst: slot 1: the PC registrar on dev-01 could not be reached; its record is kept"
  printf "\nFAIL: WSL CI attestation: clear previous runner registrations: dev-01 PC registrar unreachable (exit 75); do not enable burst.\n"
  exit 75
fi
case \${FAKE_ATTEST:-pass} in
  stop) rm -f "$apply_marker" ;;
  keep-hold) echo replacement >"$hold"; nonce=replacement ;;
esac
case \${FAKE_ATTEST:-pass} in
  pass | stop | keep-hold | next-apply | unreachable-once)
    if [[ \${WSL_CI_ATTEST_RESTORE:-off} == off && "\${WSL_CI_ATTEST_OWNED_HOLD:-}" == "\$nonce" ]]; then rm -f "$hold"; fi
    if [[ \${FAKE_ATTEST:-} == next-apply && "\$nonce" != next-apply ]]; then
      echo next-apply >"$hold"
      printf "prior=3\nhold=taken\nholdid=next-apply\nrecordid=new\n" >"$apply_marker.next"
      mv -fT "$apply_marker.next" "$apply_marker"
      printf "/nix/store/aaaa-nixos-system-wsl-new\nsuccessor-request\nnew\n" >"$auto_request"
      touch "$auto_wake"
    fi
    printf "\nOK: %s WSL slots attested; burst remains OFF.\n" "\${FAKE_SLOTS:-3}" ;;
  fail)
    rm -f "$hold"
    echo "ci-burst: slot 2 is not clean"
    printf "\nFAIL: WSL CI attestation: installed slot attestation (exit 1); do not enable burst.\n"
    exit 1 ;;
esac
EOF
    chmod +x "$WSL_CI_ATTEST"
    if [[ -z ${FAKE_CALL:-} && ${FAKE_MANAGER:-current} != handoff ]]; then
      # Actual ExecStartPre uses rm before invoking the manager or the lease.
      rm -f -- "$auto_wake"
      if [[ ${FAKE_LEASE_MISSING:-no} == yes ]]; then rm "$activation_lease"; fi
    fi
    if [[ ${FAKE_LEASE_FAILURE:-no} == successor ]]; then
      flock() {
        [[ $1 == -x ]] || { command flock "$@"; return; }
        # A successor queues work after the service has claimed its wake,
        # while its worker fails before it can take the apply lease.
        printf "/nix/store/aaaa-nixos-system-wsl-new\nsuccessor-request\n-\n" >"$auto_request"
        : >"$auto_wake"
        return 1
      }
    fi
    if [[ ${FAKE_MANAGER:-current} == outgoing ]]; then
      WSL_CI_AUTO_MANAGER=$ROOT/outgoing-manager
      cat >"$WSL_CI_CLI" <<EOF
#!$(command -v bash)
exec bash -euo pipefail -c "\$FIXTURE_CONTROLLER" manager "\$@"
EOF
      if [[ ${FAKE_DISPATCH_FAIL:-no} != yes ]]; then chmod +x "$WSL_CI_CLI"; fi
      export FAKE_MANAGER=handoff INVOCATION_ID=0123456789abcdef
      flock() {
        command flock "$@"
        if [[ $1 == -x ]]; then printf "lease-ready\n" >>"$calls"; fi
      }
      attest_auto
      fail "the outgoing controller handled the new request"
    elif [[ -n ${FAKE_CALL:-} ]]; then
      $FAKE_CALL
    elif [[ ${FAKE_INTERRUPT_AFTER_DRAIN:-no} == yes ]]; then
      (
        auto_pid=$BASHPID
        INVOCATION_ID=0123456789abcdef attest_auto
      ) && fail "auto worker was not interrupted"
      [[ ! -e $state/on && -s $hold && -s $apply_marker && ! -e $auto_wake ]]
      [[ $(tail -n1 "$auto_request") == "$(marker_field recordid)" ]]
      FAKE_INTERRUPT_AFTER_DRAIN=no INVOCATION_ID=0123456789abcdef attest_auto
    elif [[ -n ${FAKE_CONTROL_CONTENTION:-} ]]; then
      exec 9>"$runtime/control"
      flock -n 9
      INVOCATION_ID=0123456789abcdef attest_auto
      [[ -s $auto_request && ! -e $auto_wake && ! -e $state/on ]]
      [[ $(hold_id "$hold") == operator && $(marker_field prior) == 3 && $(marker_field recordid) == old ]]
      printf "deferred: %s\n" "$(attest_result)" >>"$calls"
      if [[ $FAKE_CONTROL_CONTENTION == successor ]]; then
        # A successor acquired control before the restore attempt, but only
        # observes the pool and adopts the record after auto has finished.
        touch "$store"
        apply_drain
        printf "takeover prior=%s\n" "$(marker_field prior)" >>"$calls"
        exec 9>&-
      else
        exec 9>&-
        touch "$store"
        echo "fingerprint 3" >"$state/verified"
        INVOCATION_ID=0123456789abcdef attest_auto
      fi
    else
      INVOCATION_ID=0123456789abcdef attest_auto
    fi
    if [[ ${FAKE_BOOT_RETRY:-no} == yes ]]; then
      [[ $(attest_result) == "$auto_waiting" && -s $auto_request && ! -e $auto_wake ]]
      # On boot, there is no /run wake. The service is pulled in by its
      # boot target and consumes the durable request directly.
      FAKE_INTEROP=yes INVOCATION_ID=0123456789abcdef attest_auto
    fi
  '
  env "$@" ROOT="$root" AUTO_LIB="$auto_lib" HOLD_LIB="$hold_lib" REPORT_LIB="$report_lib" \
    FIXTURE_CONTROLLER="$fixture" bash -euo pipefail -c "$fixture" >"$root/out" 2>&1 || status=$?
  cp "$root/out" "$root/$name.out"
  printf '%s\n' "$status"
}

result() { cat "$root/store/attest-result"; }
called() { grep -q -- "$1" "$root/calls" 2>/dev/null; }
held() { [[ -s $root/store/operator-hold ]]; }
notice() { cat "$root/store.notice" 2>/dev/null; }
request() { [[ -s $root/store/attest-pending ]]; }
generation=/nix/store/aaaa-nixos-system-wsl-new
stamp='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z'

status=$(run outside FAKE_UNIT=no)
{ [[ $status != 0 ]] && grep -q 'attest-auto runs only as the attest-auto systemd unit' "$root/out" &&
  ! called attest && request && [[ ! -e $root/runtime/attest-wake ]]; } || die 'ran outside its unit or rearmed its wake'
echo 'PASS: attest-auto refuses to run outside its own unit invocation'

status=$(run waiting FAKE_INTEROP=no)
{ [[ $status == 0 && $(result) == 'attest: WAITING: no Windows session/WSL interop; will retry at next Windows logon' ]] &&
  ! called attest && ! called drain_for_apply && request && ! held && [[ ! -e $root/runtime/attest-wake ]]; } || die 'no interop'
[[ $(notice) == *'waiting for a Windows session'* && $(stat -c %a "$root/store.notice") == 644 ]] || die 'no notice while waiting'
echo 'PASS: without Windows interop it fails closed with WAITING, changes nothing and keeps the request'

status=$(run mode FAKE_MODE=nat)
{ [[ $status == 0 && $(result) == *'WAITING: WSL runs in nat networking mode but this apply declares mirrored; run "wsl --shutdown"'* ]] &&
  ! called attest && ! called drain_for_apply && request && ! held && [[ ! -e $root/runtime/attest-wake ]]; } || die 'mode mismatch'
echo 'PASS: a networking mode the VM has not yet taken waits for the WSL restart and keeps the request'

attempts() { grep -c '^attest --auto' "$root/calls"; }
status=$(run registrar-once FAKE_ATTEST=unreachable-once)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; 3 WSL slots attested; pool off, as before" &&
  [[ $(attempts) == 2 ]] && called 'sleep 60' && ! request && ! held; } || die 'a transient registrar failure was not retried to a pass'
status=$(run registrar-once-operator FAKE_ATTEST=unreachable-once FAKE_HOLD=yes)
{ [[ $status == 0 && $(attempts) == 2 && $(cat "$root/store/operator-hold") == operator ]] &&
  result | grep -q 'operator hold from before the apply is kept'; } || die 'a retry released an operator hold'
status=$(run registrar-down FAKE_ATTEST=unreachable)
{ [[ $status == 0 && $(attempts) == 7 ]] && result | grep -Eq "^attest: FAIL at $stamp: clear previous runner registrations: dev-01 PC registrar unreachable" &&
  held && ! request; } || die 'retries against an unreachable registrar were not bounded, or did not fail closed'
[[ $(notice) == *"could not reach dev-01's PC registrar"* ]] || die 'no notice after the registrar retries ran out'
status=$(run registrar-hold-changed FAKE_ATTEST=unreachable FAKE_SLEEP_HOLD=yes)
{ [[ $status == 0 && $(attempts) == 1 && $(cat "$root/store/operator-hold") == console ]] &&
  result | grep -q 'retry stopped: the apply, the operator hold or the pool changed' &&
  [[ $(notice) != *"could not reach dev-01"* ]]; } ||
  die 'a retry went on after the operator changed the hold, or its stop was reported as an unreachable registrar'
echo 'PASS: an unreachable PC registrar is retried with bounded backoff, never past a changed hold, and fails closed'

status=$(run handoff FAKE_MANAGER=outgoing FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; 3 WSL slots attested; pool restored on \(3 slots\)" &&
  [[ $(head -n 2 "$root/calls") == $'lease-ready\nhandoff' && ! -e $root/runtime/attest-wake ]] &&
  called 'turn_on hold=absent' && ! request && ! held; } || die 'outgoing unit did not hand off before touching the request'
echo 'PASS: the queued worker waits for the lease, hands off to the installed manager, and restores once'

status=$(run no-lease FAKE_LEASE_MISSING=yes)
{ [[ $status != 0 && ! -e $root/runtime/attest-wake ]] && request && ! called attest; } ||
  die 'early lease failure did not leave the durable request without a wake'
status=$(run lock-failed FAKE_LEASE_FAILURE=successor)
{ [[ $status != 0 && -f $root/runtime/attest-wake ]] &&
  grep -Fxq successor-request "$root/store/attest-pending" && ! called attest; } ||
  die 'early lease failure consumed a successor request or wake'

status=$(run dispatch-failed FAKE_MANAGER=outgoing FAKE_DISPATCH_FAIL=yes)
{ [[ $status != 0 && ! -e $root/runtime/attest-wake ]] && request && ! called attest && ! held; } ||
  die 'failed dispatch did not leave the work pending without rearming its wake'
status=$(run empty-wake FAKE_EMPTY_WAKE=yes)
{ [[ $status == 0 && ! -e $root/runtime/attest-wake ]] && ! request && ! called attest && ! held; } ||
  die 'a wake left by a request already consumed did not exit quietly'
echo 'PASS: failed and empty dispatches consume the wake without retrying'

status=$(run boot-retry FAKE_INTEROP=no FAKE_BOOT_RETRY=yes)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; 3 WSL slots attested; pool off, as before" &&
  called attest && ! request && ! held && [[ ! -e $root/runtime/attest-wake ]]; } ||
  die 'boot without a wake did not retry the pending request'
echo 'PASS: boot retries a durable WAITING request even without a runtime wake'

for slots in 2 3; do
  status=$(run current FAKE_RECEIPT=current "FAKE_SLOTS=$slots")
  { [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; receipt unchanged, nothing to re-run" &&
    ! called attest && ! request; } || die "unchanged $slots-slot receipt"
done
echo 'PASS: an apply that leaves a two- or three-slot receipt valid re-runs nothing'

for change in request generation; do
  status=$(run "successor-$change" FAKE_RECEIPT=current FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator \
    "FAKE_REPLACE_DURING_CHECK=$change")
  { [[ $status == 0 ]] && called 'successor admission hold=operator' && called 'turn_on hold=absent' &&
    [[ ! -e $root/runtime/attest-wake ]] && ! request && ! held; } ||
    die 'the outgoing worker changed the hold or acknowledged the successor activation'
done
status=$(run successor-record FAKE_RECEIPT=current FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator \
  FAKE_REPLACE_DURING_CHECK=record)
{ [[ $status == 0 && $(<"$root/store/operator-hold") == successor ]] &&
  grep -Fxq 'recordid=new' "$root/store/apply-restore" && ! called turn_on; } ||
  die 'the outgoing worker released an apply hold installed before its new request'
echo 'PASS: superseded work leaves a newer request, generation and restore record to their owner'

status=$(run off-pass FAKE_SLOTS=2)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; 2 WSL slots attested; pool off, as before" &&
  grep -Eq '^attest --auto owned=[0-9a-f-]{36} hold=[0-9a-f-]{36}$' "$root/calls" && ! called turn_ && ! held && ! request; } || die 'pass with the pool off'
[[ ! -e $root/store.notice ]] || die 'notice kept after a pass'
echo 'PASS: pool off, no hold: attests, keeps the pool off and leaves no hold'

status=$(run on-pass FAKE_POOL=on)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; 3 WSL slots attested; pool restored on \(3 slots\)" &&
  grep -Eq '^drain_for_apply 0 hold=[0-9a-f-]{36}$' "$root/calls" && grep -Eq '^attest --auto owned=[0-9a-f-]{36} hold=[0-9a-f-]{36}$' "$root/calls" &&
  called 'turn_on hold=absent' && ! held && ! request; } || die 'pass with the pool on'
echo 'PASS: pool on: drains under its own hold, attests, and restores the pool on'

status=$(run on-held-pass FAKE_POOL=on FAKE_HOLD=yes)
{ [[ $status == 0 ]] && called 'drain_for_apply 0 hold=operator' && called 'attest --auto owned= hold=operator' &&
  result | grep -q 'operator hold from before the apply is kept' && ! called turn_on &&
  [[ $(cat "$root/store/operator-hold") == operator ]]; } || die 'existing hold replaced'
echo 'PASS: without a drain record automatic attestation keeps the existing operator hold'

status=$(run kept-hold FAKE_POOL=on FAKE_ATTEST=keep-hold)
{ [[ $status == 0 ]] &&
  result | grep -Eqx "attest: PASS at $stamp for $generation; 3 WSL slots attested; operator hold set or changed during the run is kept; pool stays off" &&
  ! called turn_on && held; } || die 'restored over a kept hold'
echo 'PASS: a hold the attestation kept (set or changed during the run) keeps the pool off'

status=$(run interrupted-drain FAKE_POOL=on FAKE_INTERRUPT_AFTER_DRAIN=yes)
{ [[ $status == 0 ]] && called 'turn_on hold=absent' && ! held && ! request &&
  result | grep -Eq 'PASS.*pool restored on'; } || die 'boot lost the restore record created before the interrupted drain'
echo 'PASS: interrupted worker resumes an auto-created restore record on boot'

for receipt in stale current; do
  status=$(run "takeover-$receipt" FAKE_RECEIPT="$receipt" FAKE_TAKEOVER=yes FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator)
  if ! { [[ $status == 0 ]] && called 'takeover prior=3' && held && ! called turn_on &&
    result | grep -Eq 'PASS.*restore cancelled' && grep -Fxq 'prior=3' "$root/store/apply-restore"; }; then
    die "$receipt receipt lost the prior slot count at takeover"
  fi
done
echo 'PASS: a new console apply can adopt the prior slot count before either PASS path admits restore'

for receipt in stale current; do
  for resume in successor boot; do
    status=$(run "contended-$receipt-$resume" FAKE_RECEIPT="$receipt" FAKE_CONTROL_CONTENTION="$resume" \
      FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator)
    { [[ $status == 0 ]] && called 'deferred: attest: PASS.*restoring the pool failed: ci-burst: another toggle/verification is running'; } ||
      die "$receipt receipt discarded work before the successor acquired restore intent"
    if [[ $resume == successor ]]; then
      { called 'takeover prior=3' && held && ! called turn_on; } || die 'successor did not adopt contended restore'
    else
      { called 'turn_on hold=absent' && ! held && ! request; } || die 'boot did not complete the pending restore'
    fi
  done
done
echo 'PASS: control contention retains restore intent for successor adoption or boot retry, for both PASS paths'

status=$(run fail FAKE_POOL=on FAKE_ATTEST=fail)
log=$(result | awk -F '; log: ' 'NF == 2 { print $2 }')
{ [[ $status == 0 ]] &&
  result | grep -Eqx "attest: FAIL at $stamp: installed slot attestation \(exit 1\): ci-burst: slot 2 is not clean; log: .*/attest-logs/[0-9TZ]+\.log" &&
  [[ -f $log && $(tail -n 1 "$log") == "$(result)" ]] && ! called turn_on && held && ! request; } || die 'failure'
[[ $(notice) == *'attestation after your last apply FAILED'* && $(notice) == *'slot 2 is not clean'* &&
$(notice) == *'sudo ci-burst attest --release-hold'* ]] || die 'no failure notice'
echo 'PASS: a failure leaves the pool off and held, keeps the receipt log and ends it with the result line'

# A request for another generation (an apply superseded by a rollback) is
# dropped without attesting.
status=$(run stale-request FAKE_REQUEST=/nix/store/bbbb-nixos-system-wsl-old)
{ [[ $status == 0 ]] && grep -q '^attest: request for /nix/store/bbbb-nixos-system-wsl-old dropped' "$root/out" &&
  ! called attest && ! request && [[ ! -e $root/store/attest-result && ! -e $root/runtime/attest-wake ]]; } || die 'stale request'
echo 'PASS: a request for a generation that is no longer running is dropped without attesting'

marker() { awk '!/^recordid=/' "$root/store/apply-restore" 2>/dev/null | tr '\n' ','; }

# The console half of an apply: what it records, holds and drains.
status=$(run drain-on FAKE_POOL=on FAKE_CALL=apply_drain)
{ [[ $status == 0 ]] && grep -Eq '^drain_for_apply 0 hold=[0-9a-f-]{36}$' "$root/calls" && held &&
  [[ $(marker) == "prior=3,hold=taken,holdid=$(cat "$root/store/operator-hold")," ]]; } || die 'drain of a running pool'
echo 'PASS: apply-drain on a running pool records "was on", takes its own hold and drains with waiting'

status=$(run drain-off FAKE_CALL=apply_drain)
{ [[ $status == 0 ]] && [[ $(marker) == "prior=off,hold=taken,holdid=$(cat "$root/store/operator-hold")," ]]; } || die 'drain of an off pool'
echo 'PASS: apply-drain on an off pool records "was off" and holds it'

# The first drain stopped after writing its record but before the pool went
# off: the hold in place is the apply's own, and the pool is still on.
status=$(run drain-interrupted FAKE_POOL=on FAKE_HOLD=yes FAKE_MARKER=prior=2,hold=taken,holdid=operator FAKE_CALL=apply_drain)
{ [[ $status == 0 && $(marker) == "prior=3,hold=taken,holdid=$(cat "$root/store/operator-hold")," &&
$(cat "$root/store/operator-hold") != operator ]] && grep -q 'continuing an earlier drain (pool was 3)' "$root/out"; } ||
  die 'interrupted drain adopted the apply hold as the operator'"'"'s'
echo 'PASS: a retried drain does not mistake the apply'"'"'s own hold for the operator'"'"'s'

status=$(run drain-operator-hold FAKE_POOL=on FAKE_HOLD=yes FAKE_CALL=apply_drain)
{ [[ $status == 0 && $(marker) == 'prior=3,hold=kept,holdid=operator,' && $(cat "$root/store/operator-hold") == operator ]]; } ||
  die 'drain over an operator hold'
echo 'PASS: apply-drain keeps an operator hold as it is and records that it is theirs'

status=$(run drain-again FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator FAKE_CALL=apply_drain)
{ [[ $status == 0 && $(marker) == "prior=3,hold=taken,holdid=$(cat "$root/store/operator-hold")," &&
$(cat "$root/store/operator-hold") != operator ]] && grep -q 'continuing an earlier drain' "$root/out"; } ||
  die 'repeated drain'
echo 'PASS: a repeated apply keeps the record of what the pool originally was'

# The unit's side: the apply already drained the pool, so the record decides.
status=$(run marker-on FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; 3 WSL slots attested; pool restored on \(3 slots\)" &&
  called 'attest --auto owned=operator' && called 'turn_on hold=absent' && ! held && [[ -z $(marker) ]]; } || die 'restore from the record'
echo 'PASS: a pool the apply drained is restored on after a passing attestation, and the apply hold is released'

status=$(run marker-kept FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=kept,holdid=operator)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; 3 WSL slots attested; operator hold from before the apply is kept; pool stays off" &&
  called 'attest --auto owned= hold=operator' && ! called turn_on && held && [[ -z $(marker) ]]; } || die 'operator hold cleared'
echo 'PASS: an operator hold present before the apply survives a passing attestation, with the pool off'

status=$(run marker-off FAKE_HOLD=yes FAKE_MARKER=prior=off,hold=taken,holdid=operator)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; 3 WSL slots attested; pool off, as before" && ! called turn_on && ! held; } ||
  die 'off pool turned on'
echo 'PASS: a pool that was off before the apply stays off and unheld'

status=$(run marker-current FAKE_RECEIPT=current FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; receipt unchanged, nothing to re-run; pool restored on \(3 slots\)" &&
  ! called attest && ! held && [[ -z $(marker) ]]; } || die 'unchanged receipt did not restore'
echo 'PASS: an unchanged receipt still restores the pool the apply drained'

status=$(run marker-fail FAKE_ATTEST=fail FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator)
{ [[ $status == 0 ]] && result | grep -q "^attest: FAIL" && ! called turn_on && held && [[ -z $(marker) ]]; } || die 'failure restored the pool'
echo 'PASS: a failed attestation leaves the pool off and held'

status=$(run abort FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator FAKE_CALL=apply_abort)
{ [[ $status == 0 ]] && called 'turn_on hold=absent' && ! held && [[ -z $(marker) ]] &&
  grep -q 'apply did not activate; restored; pool restored on (3 slots)' "$root/out"; } || die 'abort'
echo 'PASS: an apply that activated nothing puts the pool and hold back as they were'

# A detached apply may still own the activation lease. A new invocation
# cannot adopt its drain even if the pool is already off.
status=$(run drain-lease FAKE_POOL=on FAKE_LEASE_HELD=1 FAKE_CALL=apply_drain)
{ [[ $status != 0 ]] && grep -q 'another apply is in progress' "$root/out" && ! held && [[ -z $(marker) ]] &&
  ! called drain_for_apply; } || die 'drain under a held lease'
echo 'PASS: a running pool is not drained under a held lease, and no hold or record is left behind'
status=$(run drain-lease-off FAKE_LEASE_HELD=1 FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator FAKE_CALL=apply_drain)
{ [[ $status != 0 && $(marker) == 'prior=3,hold=taken,holdid=operator,' ]] &&
  [[ $(cat "$root/store/operator-hold") == operator ]] && ! called drain_for_apply; } || die 'detached apply lost its drain'
echo 'PASS: an off pool under a pending apply retains its exact hold and restore record'

# A record whose hold is gone or changed is stale: nobody may turn the pool on
# from it.
status=$(run stale-released FAKE_MARKER=prior=3,hold=taken,holdid=operator)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; 3 WSL slots attested; pool off, as before" && ! called turn_on && [[ -z $(marker) ]]; } ||
  die 'stale record, hold released'
status=$(run stale-current FAKE_RECEIPT=current FAKE_MARKER=prior=3,hold=taken,holdid=operator)
{ [[ $status == 0 ]] && result | grep -Eqx "attest: PASS at $stamp for $generation; receipt unchanged, nothing to re-run" && ! called turn_on && [[ -z $(marker) ]]; } ||
  die 'stale record, unchanged receipt'
status=$(run stale-replaced FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=somebody-else)
{ [[ $status == 0 ]] && ! called turn_on && called 'attest --auto owned= hold=operator' && held && [[ -z $(marker) ]]; } || die 'stale record, replaced hold'
status=$(run stale-abort FAKE_MARKER=prior=3,hold=taken,holdid=operator FAKE_CALL=apply_abort)
{ [[ $status == 0 ]] && ! called turn_on && grep -q 'nothing to restore' "$root/out"; } || die 'stale record, abort'
echo 'PASS: a record whose hold was released, replaced or lifted never turns on a pool'

status=$(run late-stop FAKE_ATTEST=stop FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator)
{ [[ $status == 0 ]] && result | grep -q 'pool stays off (restore cancelled)' && ! called turn_on; } ||
  die 'a stop requested during the attestation was lost'
echo 'PASS: removing the restore record during attestation prevents startup after PASS'

status=$(run reassert-on-drain FAKE_REASSERT=1 FAKE_CALL=apply_drain)
[[ $status == 0 && $(cat "$root/store/operator-hold") == reasserted && $(marker) == prior=off,hold=kept,* ]] ||
  die 'apply drain overwrote a newly asserted hold'
status=$(run reassert-on-restore FAKE_REASSERT=1 FAKE_HOLD=yes FAKE_MARKER=prior=3,hold=taken,holdid=operator FAKE_CALL=restore_pool)
{ [[ $status == 0 && $(cat "$root/store/operator-hold") == reasserted ]] && ! called turn_on; } ||
  die 'apply restore deleted a newly asserted hold'
echo 'PASS: asserting a new hold upon admission blocks both replacement and release'

for vars in unrecorded recorded; do
  args=(FAKE_ATTEST=next-apply)
  if [[ $vars == recorded ]]; then args+=(FAKE_HOLD=yes 'FAKE_MARKER=prior=off,hold=taken,holdid=operator'); fi
  status=$(run "new-record-$vars" "${args[@]}")
  { [[ $status == 0 ]] && called 'attest --auto owned=next-apply' && called 'turn_on hold=absent' &&
    result | grep -q 'pool restored on (3 slots)' && ! held; } || die 'the outgoing unit deleted a newer apply record'
done
echo 'PASS: a newer apply retains its hold and restores its pool after the prior unit finishes'

status=$(run stop-on-prior-read FAKE_STOP_ON_READ=1 FAKE_POOL=on FAKE_CALL=apply_drain)
{ [[ $status != 0 && -z $(marker) ]] && ! held && ! called drain_for_apply &&
  grep -q 'a stop superseded the apply drain' "$root/out"; } || die 'apply adopted a stop epoch that changed while reading prior state'
echo 'PASS: a stop during the prior-state observation cannot publish a restore intent'

status=$(run drain-failure FAKE_POOL=on FAKE_DRAIN_FAIL=1)
{ [[ $status == 0 && -e $root/pool-on ]] && ! called attest && held &&
  [[ $(result) == 'attest: FAIL at '*': drain before attestation; jobs may still be running;'* &&
  $(notice) == *'jobs may still be running'* && $(notice) == *'Retry apply'* && $(notice) == *'ci-burst off'* &&
  $(notice) != *'OFF and HELD'* && $(notice) != *'ci-burst attest'* ]]; } || die 'drain failure notice claims the pool is off'
echo 'PASS: a failed drain leaves jobs alone and the notice explains retry versus immediate stop'

status=$(run cut-before-attest FAKE_POOL=on FAKE_CUT_BEFORE_ATTEST=1)
{ [[ $status == 0 && ! -e $root/pool-on && -z $(marker) ]] && ! called turn_on && ! called drain_for_apply &&
  result | grep -q 'pool off, as before'; } || die 'automatic attestation restored a cut pool from a stale on-toggle'
echo 'PASS: auto sees the cutoff before stop teardown and cannot recreate restore intent'
