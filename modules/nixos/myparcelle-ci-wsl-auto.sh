# shellcheck shell=bash
# Attestation after an apply, run by the root attest-auto unit. Sourced only
# by the root controller. Applying a reviewed, merged revision on the local
# console authorizes this run and the release of only an unchanged operator
# hold present at its start (or the hold it takes itself); the trigger is a
# root-only request file written by NixOS activation of a switch.
# shellcheck disable=SC2154 # Globals are assigned by the controller.

auto_unit=$prefix-attest-auto.service
auto_request=$store_dir/attest-request
auto_result=$store_dir/attest-result
auto_logs=$store_dir/attest-logs
auto_waiting='attest: WAITING: no Windows session/WSL interop; will retry at next Windows logon'

# True only inside the running attest-auto unit and the processes it starts:
# systemd gives every activation a fresh invocation ID, which only root and
# the unit itself can see in the environment.
from_auto_unit() {
  local id
  [[ -n ${INVOCATION_ID:-} ]] || return 1
  id=$(systemctl show -p InvocationID --value "$auto_unit") || return 1
  [[ $id == "$INVOCATION_ID" ]]
}

# The attestation's sub-verbs run from the local console or from that unit.
attest_caller() { [[ -t 0 ]] || from_auto_unit; }

utc_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

record_result() {
  local next
  next=$(mktemp "$auto_result.XXXXXX")
  printf '%s\n' "$1" >"$next"
  mv -fT -- "$next" "$auto_result"
  sync "$store_dir"
  write_notice "$1"
  printf '%s\n' "$1"
}

attest_result() {
  if [[ -s $auto_result ]]; then cat -- "$auto_result"; fi
}

# Consume the request only while it still names this generation.
clear_request() {
  if [[ -f $auto_request && $(<"$auto_request") == "$1" ]]; then
    rm -f -- "$auto_request"
    sync "$store_dir"
  fi
}

# The native canaries need the Windows user's session through WSL interop.
# A unit has no WSL_INTEROP; /init then uses the distro's own interop server.
windows_interop() {
  local powershell=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe answer attempt
  for attempt in 1 2 3; do
    if [[ -x $powershell ]] &&
      answer=$(timeout 20s "$powershell" -NoProfile -NonInteractive -Command '[Environment]::UserName' </dev/null 2>/dev/null) &&
      [[ -n ${answer//[[:space:]]/} ]]; then
      return 0
    fi
    ((attempt == 3)) || sleep 10
  done
  return 1
}

receipt_current() {
  local saved slots
  [[ -f $store ]] && (open_state) && [[ -s $state/verified ]] || return 1
  read -r saved slots <"$state/verified"
  [[ $slots == 3 ]] || return 1
  systemctl start "$prefix-egress.service"
  [[ $(verify_fingerprint) == "$saved" ]]
}

# The phase and the most specific failure line of an attestation log.
failure_reason() {
  awk '
    { while (sub(/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z /, "")) {} }
    /^FAIL: WSL CI attestation: / {
      phase = substr($0, length("FAIL: WSL CI attestation: ") + 1)
      sub(/; do not enable burst\.$/, "", phase)
      next
    }
    /^(ci-burst: |FAIL: )/ { detail = $0 }
    END {
      if (phase == "" && detail == "") print "no FAIL line; see the log"
      else if (detail == "") print phase
      else if (phase == "") print detail
      else print phase ": " detail
    }
  ' "$1"
}

auto_attest() {
  local generation=$1 log prior=off status=0 line old
  local -a logs
  install -d -m 0700 "$auto_logs"
  mapfile -t logs < <(find "$auto_logs" -maxdepth 1 -name '*.log' -printf '%f\n' | sort -r)
  for old in "${logs[@]:9}"; do rm -f -- "$auto_logs/$old"; done
  log=$auto_logs/$(date -u +%Y%m%dT%H%M%SZ).log
  record_result "attest: RUNNING since $(utc_now) for $generation; log: $log"
  if [[ -f $store ]] && (open_state) && [[ -f $state/on ]]; then
    prior=$(pool_slots) || prior=off
  fi
  # Same as ci-burst off --hold, except that an operator hold already in
  # place is kept as it is rather than replaced.
  if [[ $(burst_status) != 'WSL burst off: 0 active slots'* ]] && ! (
    printf 'HOST: draining before attestation: %s\n' "$(burst_status)"
    slot_lock
    if [[ ! -f $hold ]]; then replace_hold "$hold"; fi
    sync "$store_dir"
    slot_unlock
    turn_off wait
  ) >>"$log" 2>&1; then
    status=1
    printf '%s\n' 'FAIL: WSL CI attestation: drain before attestation (exit 1); do not enable burst.' >>"$log"
  fi
  if ((status == 0)); then
    "$WSL_CI_ATTEST" --auto 2>&1 | TZ=UTC awk '{ print strftime("%Y-%m-%dT%H:%M:%SZ"), $0; fflush() }' >>"$log" || status=$?
  fi
  if ((status == 0)) && grep -q ' OK: three WSL slots attested' "$log"; then
    line="attest: PASS at $(utc_now) for $generation"
    if [[ -f $hold ]]; then
      line+='; operator hold set or changed during the run is kept; pool stays off'
    elif [[ $prior == off ]]; then
      line+='; pool off, as before'
    elif (turn_on) >>"$log" 2>&1; then
      line+="; pool restored on ($(pool_slots) slots)"
    else
      line+="; restoring the pool failed: $(failure_reason "$log"); log: $log"
    fi
  else
    # Leave the pool off and held, whatever the failure.
    slot_lock
    if [[ ! -f $hold ]]; then replace_hold "$hold"; fi
    sync "$store_dir"
    slot_unlock
    line="attest: FAIL at $(utc_now): $(failure_reason "$log"); log: $log"
  fi
  printf '%s\n' "$line" >>"$log"
  record_result "$line"
}

attest_auto() {
  local requested generation lease
  from_auto_unit || fail 'attest-auto runs only as the attest-auto systemd unit'
  while [[ -s $auto_request ]]; do
    # An apply holds the activation lease, shared, until it has completed.
    exec {lease}<"$activation_lease"
    flock -x "$lease"
    exec {lease}<&-
    [[ -s $auto_request ]] || break
    requested=$(<"$auto_request")
    generation=$(readlink -f /run/current-system)
    if [[ $requested != "$generation" ]]; then
      printf 'attest: request for %s dropped; %s is running\n' "$requested" "$generation"
      clear_request "$requested"
      continue
    fi
    if receipt_current; then
      clear_request "$generation"
      record_result "attest: PASS at $(utc_now) for $generation; receipt unchanged, nothing to re-run"
      continue
    fi
    if ! windows_interop; then
      record_result "$auto_waiting"
      return 0
    fi
    auto_attest "$generation"
    clear_request "$generation"
  done
}
