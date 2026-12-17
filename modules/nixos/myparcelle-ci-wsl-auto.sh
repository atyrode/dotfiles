# shellcheck shell=bash
# Attestation after an apply, run by the root attest-auto unit. Sourced only
# by the root controller. Applying a reviewed, merged revision on the local
# console authorizes this run and only the release of a hold it owns.
# The trigger is a root-only request file written by NixOS activation.
# shellcheck disable=SC2154 # Globals are assigned by the controller.

auto_unit=$prefix-attest-auto.service
auto_request=$store_dir/attest-pending
auto_wake=$runtime/attest-wake
auto_result=$store_dir/attest-result
auto_logs=$store_dir/attest-logs
# What `atyrode apply` on the console recorded before draining the pool: whether
# the pool was on (`prior`: its slot count, or off) and whose operator hold is in
# place (`hold`: kept = the operator's own, taken = set by that apply, whose
# nonce is `holdid`). The unit consumes it, so the pool and hold are restored
# as they were without a second mechanism.
apply_marker=$store_dir/apply-restore
auto_waiting='attest: WAITING: no Windows session/WSL interop; will retry at next Windows logon'
auto_registrar_waiting='attest: WAITING: dev-01 PC registrar unreachable'
# The mode is set in Windows (.wslconfig) and only read by the VM at its start.
networking_mode_running() { /bin/wslinfo --networking-mode; }
auto_mode_waiting() {
  printf 'attest: WAITING: WSL runs in %s networking mode but this apply declares %s; run "wsl --shutdown" in Windows and reopen WSL, the pending attestation then runs by itself' \
    "$(networking_mode_running)" "$WSL_CI_NETWORKING_MODE"
}
# Seconds before each retry of an attestation that could not reach dev-01's PC
# registrar to check the previous runner registrations (attest exit 75): about
# 45 minutes in all, then it fails as any attestation does.
auto_registrar_backoff=(60 120 240 480 900 900)

# Match the activation ID systemd passes to the unit and its descendants.
# The ID is public via systemctl; the controller already requires root.
from_auto_unit() {
  local id
  [[ -n ${INVOCATION_ID:-} ]] || return 1
  id=$(systemctl show -p InvocationID --value "$auto_unit") || return 1
  [[ $id == "$INVOCATION_ID" ]]
}

# The attestation's sub-verbs run from the local console or from that unit.
attest_caller() { [[ -t 0 ]] || from_auto_unit; }

marker_field() {
  [[ -f $apply_marker ]] || return 0
  awk -F= -v key="$1" '$1 == key { print substr($0, length(key) + 2); exit }' "$apply_marker"
}

write_marker() { # prior hold holdid [recordid]
  local next record=${4:-}
  [[ -n $record ]] || record=$(</proc/sys/kernel/random/uuid)
  next=$(mktemp "$apply_marker.XXXXXX")
  printf 'prior=%s\nhold=%s\nholdid=%s\nrecordid=%s\n' "$1" "$2" "$3" "$record" >"$next"
  mv -fT -- "$next" "$apply_marker"
  sync "$store_dir"
}

# Commit the record association before draining. An auto-created record uses
# this request's ID, so a restart between the two atomic renames can recognize
# it without adopting anybody else's record.
bind_auto_record() {
  local next
  next=$(mktemp "$auto_request.XXXXXX")
  printf '%s\n' "$1" >"$next"
  mv -fT -- "$next" "$auto_request"
  sync "$store_dir"
}

# A record counts only while the hold it names is still in place, unchanged: a
# released, reasserted or replaced hold (or `ci-burst on`/`off`/`release`)
# means someone else decided the pool's state since, so it is dropped.
marker_valid() {
  [[ -f $apply_marker && -f $hold && $(hold_id "$hold") == "$(marker_field holdid)" ]]
}

drop_stale_marker() {
  if [[ -f $apply_marker ]] && ! marker_valid; then
    rm -f -- "$apply_marker"
    sync "$store_dir"
  fi
}

# The console half of `atyrode apply` on this host: hold the pool (keeping an
# operator hold already in place), remember what it was, and wait for jobs.
# Explicit off is intentionally a separate immediate stop. Local console only.
apply_drain() {
  local prior=off kind=taken id=absent pool_off=no seq
  seq=$(cut_seq)
  control_lock
  if [[ ! -f $store ]]; then
    printf 'WSL CI: no pool store; nothing to drain\n'
    return 0
  fi
  if (open_state) && [[ -f $state/on ]]; then prior=$(pool_slots) || prior=off; fi
  if [[ $(burst_status) == 'WSL burst off: 0 active slots'* ]]; then pool_off=yes; fi
  # Even an off pool may already belong to a detached apply. Refuse before
  # adopting its hold or record; legacy launchers do not invoke this verb.
  exec 7<"$activation_lease" || fail 'WSL apply interlock is missing'
  flock -x -n 7 ||
    fail 'WSL CI verification or another apply is in progress; nothing was drained'
  exec 7<&-
  hold_lock
  [[ $(cut_seq) == "$seq" ]] || fail 'a stop superseded the apply drain'
  if [[ $prior != off && ! -e $runtime/lifted ]]; then
    fail 'the active pool is already cut; finish ci-burst off before applying'
  fi
  drop_stale_marker
  if [[ -f $hold ]]; then
    kind=kept
    id=$(hold_id "$hold")
  fi
  # An earlier run of this apply that drained and then stopped keeps its
  # record while its hold stands. It may have stopped after writing the record
  # but before the pool went off: the hold in place is then the apply's own,
  # whatever the pool is now. The recorded pool stands unless the pool is
  # still on, in which case what is running now is the truth.
  if [[ -f $apply_marker ]] && marker_valid; then
    [[ $prior != off ]] || prior=$(marker_field prior)
    printf 'WSL CI: continuing an earlier drain (pool was %s)\n' "$prior"
    kind=$(marker_field hold)
    if [[ $kind == taken ]]; then
      # The previous attestation must not release this apply's hold.
      replace_hold "$hold"
      id=$(hold_id "$hold")
    fi
    write_marker "$prior" "$kind" "$id"
  else
    if [[ $kind == taken ]]; then
      replace_hold "$hold"
      sync "$store_dir"
      id=$(hold_id "$hold")
      printf '%s\n' 'Operator hold set for the apply; automatic starts are disabled.'
    else
      printf '%s\n' 'Operator hold already set; it stays as it is.'
    fi
    write_marker "$prior" "$kind" "$id"
  fi
  hold_unlock
  if [[ $prior != off && $kind == taken ]]; then
    printf '%s\n' 'WSL CI: changes to isolation policy invalidate the receipt. The pool can return only if the active policy has a matching receipt.'
  fi
  if [[ $pool_off == yes ]]; then
    printf 'WSL CI: the pool is off; nothing to drain\n'
  else
    drain_for_apply "$seq"
  fi
}

# The apply and the auto worker share these two fences. Do not select or
# release a hold from a successor's restore record. An absent record is '-';
# an empty expected record means the caller only owns the request/result.
auto_work_matches() {
  local generation=$1 request=$2 record=${3:-} installed
  installed=$(readlink -f /run/current-system) || return 1
  [[ $installed == "$generation" && -f $auto_request && $(<"$auto_request") == "$request" ]] || return 1
  [[ -z $record || $record == "$(auto_record_id)" ]]
}

auto_record_id() {
  local record
  record=$(marker_field recordid)
  printf '%s\n' "${record:--}"
}

auto_scope_lock() {
  exec {auto_scope_fd}<"$activation_lease" || fail 'the WSL apply lease is unavailable'
  flock -x "$auto_scope_fd" || fail 'could not lock the WSL apply lease'
  hold_lock || fail 'could not lock WSL CI hold state'
}

auto_scope_unlock() {
  hold_unlock
  exec {auto_scope_fd}<&-
}

# Called with the hold lock and the activation lease already held.
restore_authorized() {
  local nonce=$1 generation=${2:-} request=${3:-} record=${4:-}
  [[ -n $nonce && $(marker_field holdid) == "$nonce" ]] || return 1
  [[ -z $generation ]] || auto_work_matches "$generation" "$request" "$record"
}

# The attestation subprocess uses the same generation/request/record as
# its unit. Console attestation is checked by its existing console guards.
check_auto_attestation_scope() {
  if [[ -n ${WSL_CI_ATTEST_GENERATION:-} ]] &&
    ! auto_work_matches "$WSL_CI_ATTEST_GENERATION" "$WSL_CI_ATTEST_REQUEST" "$WSL_CI_ATTEST_RECORD"; then
    fail 'an apply superseded this attestation'
  fi
}

# Put the pool and hold back as apply-drain found them. Sets restore_note.
restore_note=
restore_pool() {
  local prior kind id auto_scope_fd
  local generation=${1:-} request=${2:-} record=${3:-}
  restore_note=
  if [[ -n $generation ]]; then
    auto_scope_lock
    if ! auto_work_matches "$generation" "$request" "$record"; then
      auto_scope_unlock
      restore_note='; pool stays off (restore cancelled)'
      return 0
    fi
  else
    hold_lock
  fi
  drop_stale_marker
  if [[ ! -f $apply_marker ]]; then
    if [[ -n $generation ]]; then auto_scope_unlock; else hold_unlock; fi
    return 0
  fi
  prior=$(marker_field prior)
  kind=$(marker_field hold)
  id=$(marker_field holdid)
  if [[ $prior == off && $kind == taken && -f $hold && $(hold_id "$hold") == "$id" ]]; then
    rm -f -- "$hold"
    sync "$store_dir"
  fi
  if [[ $kind == kept || $prior == off ]]; then
    rm -f -- "$apply_marker"
    sync "$store_dir"
  fi
  if [[ -n $generation ]]; then auto_scope_unlock; else hold_unlock; fi
  if [[ $kind == kept ]]; then
    restore_note='; operator hold from before the apply is kept; pool stays off'
  elif [[ $prior != off ]]; then
    restore_on "$id" "$generation" "$request" "$record"
  elif [[ -f $hold ]]; then
    restore_note='; operator hold set or changed meanwhile is kept; pool stays off'
  else
    restore_note='; pool off, as before'
  fi
}

# Keep the nonce in the record until turn_on admits the restore. A plain off
# invalidates it even when the verifier still holds the control lock.
restore_on() {
  local status
  set +e
  restore_note=$(
    set -e
    turn_on restore "$@" 2>&1
  )
  status=$?
  set -e
  if [[ $status == 0 ]]; then
    restore_note="; pool restored on ($(pool_slots) slots)"
  else
    if [[ $status == 3 ]]; then
      restore_note='; pool stays off (restore cancelled)'
    else
      restore_note="; restoring the pool failed: $restore_note"
    fi
  fi
}

# The apply stopped before activating anything: undo only what it changed.
apply_abort() {
  control_lock wait
  hold_lock
  drop_stale_marker
  hold_unlock
  if [[ ! -f $apply_marker ]]; then
    printf 'WSL CI: nothing to restore\n'
    return 0
  fi
  # turn_on takes this lock itself, from a subshell that would inherit ours.
  control_unlock
  restore_pool
  printf 'WSL CI: apply did not activate; restored%s\n' "$restore_note"
}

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

# Acknowledge only the exact activation, including when a second apply
# selects the same generation. The producer uses the very same hold lock.
clear_request() {
  local completed_hold=${2:-} record=${1##*$'\n'}
  hold_lock
  if [[ -f $auto_request && $(<"$auto_request") == "$1" ]]; then
    # A manual PASS supplies its reserved hold. Unlike the auto worker, it
    # leaves the pool off: retire only this request's matching restore intent,
    # not a newer drain (which can even have kept the same operator hold).
    if [[ -n $completed_hold && $record != - && $(auto_record_id) == "$record" &&
    $(marker_field holdid) == "$completed_hold" ]] && marker_valid; then
      rm -f -- "$apply_marker"
    fi
    rm -f -- "$auto_request" "$auto_wake"
    sync "$store_dir"
  fi
  hold_unlock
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
  read -r saved slots <"$state/verified" || return 1
  [[ $slots =~ ^[1-4]$ ]] && ((slots <= max_slots)) || return 1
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

# A matching, still-held restore record has not reached admission. Leave it
# adoptable by a console apply that already holds control, or retry on boot/
# logon if no successor arrives. Do not retry the same wake in this worker.
finish_auto_pass() {
  local generation=$1 request=$2 record=$3 line=$4 auto_scope_fd
  auto_scope_lock
  if auto_work_matches "$generation" "$request"; then
    if [[ $record != - && $(auto_record_id) == "$record" ]]; then
      if [[ $(marker_field hold) == taken && $(marker_field prior) != off ]] && marker_valid; then
        auto_deferred=yes
      else
        rm -f -- "$apply_marker"
      fi
    fi
    record_result "$line"
  fi
  auto_scope_unlock
  if [[ $auto_deferred == no ]]; then clear_request "$request"; fi
}

auto_attest() {
  local generation=$1 request=$2 record_id=$3 request_id=$4 log prior=off status=0 line old owned_hold='' operator_hold=''
  local seq drain_failed=0 auto_scope_fd verdict retry=0 delay held
  local -a logs
  install -d -m 0700 "$auto_logs"
  mapfile -t logs < <(find "$auto_logs" -maxdepth 1 -name '*.log' -printf '%f\n' | sort -r)
  for old in "${logs[@]:9}"; do rm -f -- "$auto_logs/$old"; done
  log=$auto_logs/$(date -u +%Y%m%dT%H%M%SZ).log
  if [[ -f $store ]]; then (open_state); fi
  auto_scope_lock
  if ! auto_work_matches "$generation" "$request" "$record_id"; then
    auto_scope_unlock
    clear_request "$request"
    return 0
  fi
  seq=$(cut_seq)
  drop_stale_marker
  if [[ -f $apply_marker ]]; then
    # The apply drained the pool before activating; its record is the truth.
    prior=$(marker_field prior)
    if [[ $(marker_field hold) == taken ]]; then owned_hold=$(marker_field holdid); fi
  elif [[ -f $state/on && -e $runtime/lifted ]]; then
    # Explicit off removes the lift under this lock before local teardown
    # clears the persisted toggle. That stale toggle cannot authorize restore.
    prior=$(pool_slots) || prior=off
  fi
  # Never authorize automatic release of a hold we cannot prove is ours.
  if [[ ! -f $hold ]]; then
    replace_hold "$hold"
    sync "$store_dir"
    owned_hold=$(hold_id "$hold")
    if [[ $prior != off ]]; then
      write_marker "$prior" taken "$owned_hold" "$request_id"
      request=$generation$'\n'$request_id$'\n'$request_id
      bind_auto_record "$request"
    fi
  elif [[ -z $owned_hold ]]; then
    operator_hold=$(hold_id "$hold")
  fi
  # A newer apply may adopt the same hold, but gets its own restore record.
  record_id=$(auto_record_id)
  record_result "attest: RUNNING since $(utc_now) for $generation; log: $log"
  auto_scope_unlock
  if [[ $(burst_status) != 'WSL burst off: 0 active slots'* ]]; then
    set +e
    (
      set -e
      printf 'HOST: draining before attestation: %s\n' "$(burst_status)"
      control_lock
      drain_for_apply "$seq" "$generation" "$request" "$record_id"
    ) >>"$log" 2>&1
    status=$?
    set -e
    if ((status != 0)); then
      drain_failed=1
      printf '%s\n' 'FAIL: WSL CI attestation: drain before attestation; do not enable burst.' >>"$log"
    fi
  fi
  # Only a registrar that could not be reached (exit 75: a connection ssh could
  # not make or keep, or the local bound) is retried, and only while this same
  # apply is pending and the hold and the pool are as that attempt left them.
  # Every attempt is a whole attestation, under the same hold rules.
  while ((status == 0)); do
    WSL_CI_ATTEST_OWNED_HOLD=$owned_hold WSL_CI_ATTEST_GENERATION=$generation \
      WSL_CI_ATTEST_REQUEST=$request WSL_CI_ATTEST_RECORD=$record_id WSL_CI_ATTEST_RESTORE=$prior \
      "$WSL_CI_ATTEST" --auto 2>&1 | TZ=UTC awk '{ print strftime("%Y-%m-%dT%H:%M:%SZ"), $0; fflush() }' >>"$log" || status=$?
    ((status == 75 && retry < ${#auto_registrar_backoff[@]})) || break
    delay=${auto_registrar_backoff[retry]}
    retry=$((retry + 1))
    auto_scope_lock
    if ! auto_work_matches "$generation" "$request" "$record_id"; then
      auto_scope_unlock
      break
    fi
    held=$(hold_id "$hold")
    record_result "$auto_registrar_waiting at $(utc_now); retry $retry of ${#auto_registrar_backoff[@]} in $((delay / 60)) min while this apply is pending; log: $log"
    auto_scope_unlock
    printf 'HOST: dev-01 PC registrar unreachable; retry %d of %d in %d s\n' "$retry" "${#auto_registrar_backoff[@]}" "$delay" >>"$log"
    sleep "$delay"
    auto_scope_lock
    if ! auto_work_matches "$generation" "$request" "$record_id" || [[ $(hold_id "$hold") != "$held" ]] ||
      [[ $(burst_status) != 'WSL burst off: 0 active slots'* ]]; then
      auto_scope_unlock
      # Its own phase: the last attempt's "registrar unreachable" is no longer why it stopped.
      printf '%s\n' 'FAIL: WSL CI attestation: retry stopped: the apply, the operator hold or the pool changed while waiting for dev-01; do not enable burst.' >>"$log"
      break
    fi
    record_result "attest: RUNNING since $(utc_now) for $generation (retry $retry after dev-01 PC registrar was unreachable); log: $log"
    auto_scope_unlock
    status=0
  done
  if ((status == 0)) &&
    verdict=$(awk '/^[^ ]+ OK: [1-4] WSL slots? attested; burst remains OFF\.$/ {
      sub(/^[^ ]+ OK: /, "")
      sub(/; burst remains OFF\.$/, "")
      print
      exit
    }' "$log") &&
    [[ -n $verdict ]]; then
    line="attest: PASS at $(utc_now) for $generation; $verdict"
    if [[ -f $hold && -n $operator_hold && $(hold_id "$hold") == "$operator_hold" ]]; then
      line+='; operator hold from before the apply is kept; pool stays off'
    elif [[ $prior != off ]] && { [[ ! -f $hold ]] || [[ -n $owned_hold && $(hold_id "$hold") == "$owned_hold" ]]; }; then
      restore_on "$owned_hold" "$generation" "$request" "$record_id"
      line+=$restore_note
    elif [[ -f $hold ]]; then
      line+='; operator hold set or changed during the run is kept; pool stays off'
    else
      line+='; pool off, as before'
    fi
    printf '%s\n' "$line" >>"$log"
    finish_auto_pass "$generation" "$request" "$record_id" "$line"
    return 0
  else
    # A drain failure leaves active jobs untouched; an attestation failure
    # after a successful drain leaves the pool off. Both retain their hold.
    if ((drain_failed)); then
      line="attest: FAIL at $(utc_now): drain before attestation; jobs may still be running; $(failure_reason "$log"); log: $log"
    else
      line="attest: FAIL at $(utc_now): $(failure_reason "$log"); log: $log"
    fi
  fi
  printf '%s\n' "$line" >>"$log"
  auto_scope_lock
  if auto_work_matches "$generation" "$request"; then
    if [[ $(auto_record_id) == "$record_id" ]]; then
      if [[ ! -f $hold ]]; then replace_hold "$hold"; fi
      if [[ $record_id != - && $drain_failed == 0 ]]; then rm -f -- "$apply_marker"; fi
    fi
    record_result "$line"
  fi
  auto_scope_unlock
  clear_request "$request"
}

attest_auto() {
  local requested generation request request_id record_id auto_scope_fd manager auto_deferred=no
  from_auto_unit || fail 'attest-auto runs only as the attest-auto systemd unit'
  while :; do
    # An apply holds the activation lease, shared, until it has completed.
    auto_scope_lock
    if [[ ! -s $auto_request ]]; then
      auto_scope_unlock
      break
    fi
    request=$(<"$auto_request")
    # Claim a later wake only while selecting its pending work under lock.
    rm -f -- "$auto_wake"
    if ! {
      read -r requested && read -r request_id && read -r record_id
    } <<<"$request" || [[ -z $requested || -z $request_id || -z $record_id ]]; then
      auto_scope_unlock
      fail 'invalid automatic attestation request'
    fi
    # A path event can start the unit before a switch reloads systemd. The
    # lease excludes that switch here; select its manager, not the old
    # immutable ExecStart that received the event. Keep the pending request
    # across the handoff so the installed manager can read it.
    manager=$(readlink -e "$WSL_CI_CLI") || fail 'cannot resolve the installed CI manager'
    if [[ $manager != "$WSL_CI_AUTO_MANAGER" ]]; then
      auto_scope_unlock
      exec "$manager" attest-auto
    fi
    generation=$(readlink -f /run/current-system)
    if [[ $requested == "$generation" && $record_id == - && $(auto_record_id) == "$request_id" ]]; then
      record_id=$request_id
      request=$generation$'\n'$request_id$'\n'$record_id
      bind_auto_record "$request"
    fi
    auto_scope_unlock
    if [[ $requested != "$generation" ]]; then
      printf 'attest: request for %s dropped; %s is running\n' "$requested" "$generation"
      clear_request "$request"
      continue
    fi
    if receipt_current; then
      restore_pool "$generation" "$request" "$record_id"
      finish_auto_pass "$generation" "$request" "$record_id" \
        "attest: PASS at $(utc_now) for $generation; receipt unchanged, nothing to re-run$restore_note"
      if [[ $auto_deferred == yes ]]; then return 0; fi
      continue
    fi
    if [[ $(networking_mode_running) != "$WSL_CI_NETWORKING_MODE" ]]; then
      auto_scope_lock
      if auto_work_matches "$generation" "$request"; then
        record_result "$(auto_mode_waiting)"
        auto_scope_unlock
        return 0
      fi
      auto_scope_unlock
      continue
    fi
    if ! windows_interop; then
      auto_scope_lock
      if auto_work_matches "$generation" "$request"; then
        record_result "$auto_waiting"
        auto_scope_unlock
        return 0
      fi
      auto_scope_unlock
      continue
    fi
    auto_attest "$generation" "$request" "$record_id" "$request_id"
    if [[ $auto_deferred == yes ]]; then return 0; fi
  done
}
