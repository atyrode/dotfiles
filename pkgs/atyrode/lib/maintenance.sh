# shellcheck shell=bash
#
# Maintenance an operator at a terminal can approve instead of being told to
# go and do it by hand: draining protected services, draining WSL CI, removing
# SSH access, rebooting into a new kernel.
#
# Sourced by bin/atyrode. Everything here is gated by interactive() -- a live
# apply job AND a stdin terminal -- so an unattended run, --json, a preview or
# a fleet deploy takes exactly the refusal it always did. The disruption
# report stays the only authority: a drain is followed by a fresh report that
# must be `safe`, and its fingerprint is what activates.
#
# The drain and SSH functions are called from apply_config and, like the
# settings helpers in apply.sh, read and update its locals: report,
# expected_disruption, acknowledge_ssh_removal, host, activation, current,
# candidate, expected_user, scopes and json.

# Protected units stopped by this run and not yet settled, as
# "scope|service|service running|sockets|sockets running" (the state before the
# stop). An entry leaves the list only when its restore decision is complete,
# so a signal in the middle of a recovery cannot lose the units after it.
# Whatever is still listed when the process exits for any reason is dealt with
# by apply_exit_cleanup.
maintenance_pending=()
maintenance_restoring=""

apply_exit_cleanup() {
  maintenance_restore all || true
  apply_scratch_cleanup
}

maintenance_systemctl() {
  optional_host_command ATYRODE_SYSTEMCTL systemctl
}

# Run systemctl in the manager that owns the unit: system units elevate, user
# units are this account's own manager.
maintenance_run() { # scope verb unit...
  local scope="$1" verb="$2" systemctl
  shift 2
  systemctl="$(maintenance_systemctl)" || return 1
  if [[ "$scope" == system ]]; then
    run_privileged "$systemctl" "$verb" "$@"
  else
    run_visible "$systemctl" --user "$verb" "$@"
  fi
}

# Read-only questions: silent, like every other probe.
maintenance_query() { # scope systemctl-args...
  local scope="$1" systemctl
  shift
  systemctl="$(maintenance_systemctl)" || return 1
  if [[ "$scope" == system ]]; then
    "$systemctl" "$@"
  else
    "$systemctl" --user "$@"
  fi
}

# The socket units that activate a service, space separated. Stopping only the
# service would let the next connection start it again under the update, so a
# manager that cannot say is a failure here, never an empty answer.
maintenance_sockets() { # scope service
  local triggers socket
  local -a sockets=()
  triggers="$(maintenance_query "$1" show --property=TriggeredBy --value -- "$2" 2>/dev/null)" || return 1
  for socket in $triggers; do
    [[ "$socket" != *.socket ]] || sockets+=("$socket")
  done
  printf '%s' "${sockets[*]}"
}

# 1 running, 0 not running; failure when the manager could not answer, which
# is not evidence of either.
maintenance_state() { # scope unit
  local status=0
  maintenance_query "$1" is-active --quiet -- "$2" 2>/dev/null || status=$?
  case "$status" in
    0) printf '1\n' ;;
    3 | 4) printf '0\n' ;;
    *) return 1 ;;
  esac
}

# Whether the activated generation wants a unit: 0 wanted, 1 not, 2 unreadable.
maintenance_wanted() { # scope unit
  local state
  state="$(maintenance_query "$1" is-enabled -- "$2" 2>/dev/null)" || true
  case "$state" in
    enabled* | alias) return 0 ;;
    disabled | static | masked* | indirect | generated | transient | not-found) return 1 ;;
    *) return 2 ;;
  esac
}

# The state a unit and its sockets are in before anything is stopped.
maintenance_capture() { # scope service
  local sockets up socket socket_up running=""
  sockets="$(maintenance_sockets "$1" "$2")" || return 1
  up="$(maintenance_state "$1" "$2")" || return 1
  for socket in $sockets; do
    socket_up="$(maintenance_state "$1" "$socket")" || return 1
    [[ "$socket_up" == 0 ]] || running+="${running:+ }$socket"
  done
  printf '%s|%s|%s|%s|%s\n' "$1" "$2" "$up" "$sockets" "$running"
}

# Whether this account's manager is the only live user manager. A user unit
# the report names without an account is one NixOS switches in every live
# manager, and only then is stopping it here the whole story.
maintenance_sole_manager() {
  local directory=/run/user entry
  [[ "$test_hooks" != 1 || -z "${_ATYRODE_TEST_RUN_USER_DIR:-}" ]] || directory="$_ATYRODE_TEST_RUN_USER_DIR"
  [[ -d "$directory" ]] || {
    printf 'false'
    return
  }
  for entry in "$directory"/*; do
    entry="${entry##*/}"
    [[ "$entry" =~ ^[0-9]+$ && "$entry" != "$(effective_uid)" ]] || continue
    printf 'false'
    return
  done
  printf 'true'
}

# "scope<TAB>service<TAB>impact" for each protected unit this activation would
# stop, restart or reload -- and only when that is the whole refusal: nothing
# unknown, no scope violation, no SSH removal, no unit that cannot be drained
# without cutting the operator off, and no manager this account does not own.
maintenance_protected_units() { # report
  jq -r --arg me "$(actual_user)" --argjson sole "$(maintenance_sole_manager)" '
    . as $r
    | [$r.effects[] | select(.protected and (.action == "stop" or .action == "restart" or .action == "reload"))] as $hit
    | select($r.status == "blocked"
        and ($r | has("sshRemovalFingerprint") | not)
        and ($hit | length) > 0
        and ([$r.effects[] | select(.action == "unknown")] | length) == 0
        and ($r.reasons | length) == ($hit | length)
        and all($r.reasons[]; test(" is a protected service and this would (stop|restart|reload) it$"))
        and all($hit[]; (.scope == "system"
            or (.scope == "user" and ((.user == $me) or (.user == null and $sole))))
          and (.drainable != false)))
    | $hit[] | [.scope, .service, .impact] | @tsv
  ' <<<"$1"
}

# The commands an operator would run themselves: appended to the refusal.
maintenance_protected_hint() { # report
  local units scope service impact sockets system_units="" user_units="" lines=""
  units="$(maintenance_protected_units "$1")" || return 0
  [[ -n "$units" ]] || return 0
  while IFS=$'\t' read -r scope service impact; do
    sockets="$(maintenance_sockets "$scope" "$service")" || sockets=""
    if [[ "$scope" == system ]]; then
      system_units+="${system_units:+ }${sockets:+$sockets }$service"
    else
      user_units+="${user_units:+ }${sockets:+$sockets }$service"
    fi
  done <<<"$units"
  [[ -z "$system_units" ]] || lines+=$'\n'"  sudo systemctl stop $system_units"
  [[ -z "$user_units" ]] || lines+=$'\n'"  systemctl --user stop $user_units"
  printf '\nto drain them yourself, run:%s\nthen apply again; or run apply from a terminal and it offers to stop them for you' "$lines"
}

maintenance_ssh_hint() { # report
  local fingerprint
  fingerprint="$(jq -r '.sshRemovalFingerprint // empty' <<<"$1")"
  [[ -n "$fingerprint" && "${maintenance_eligible:-0}" == 1 ]] || return 0
  printf '\nto remove this access, run: %s' \
    "$(render_argv atyrode apply "${original_args[@]}" --acknowledge-ssh-removal "$fingerprint")"
}

# Whether a person is answering. Eligibility is decided once, from the
# original invocation, in apply_config: a run bound to a fingerprint, a scope,
# structured output, a preview or a plan is automation and never prompts, and
# an interactive drain setting expected_disruption itself must not change
# that. On top of eligibility a real terminal must supply input; only a
# test-hooks build accepts the override.
maintenance_attended() {
  [[ "${maintenance_eligible:-0}" == 1 ]] || return 1
  [[ -t 0 || ("$test_hooks" == 1 && -n "${_ATYRODE_TEST_TTY:-}") ]] || return 1
  interactive
}

maintenance_on_signal() { # exit-status
  exit "$1"
}

# --- protected services ------------------------------------------------------

maintenance_drain_protected() {
  maintenance_attended || return 0
  local units scope service impact fresh entry up sockets socket_up stop_units
  local -a captured=()
  units="$(maintenance_protected_units "$report")" || return 0
  [[ -n "$units" ]] || return 0
  maintenance_systemctl >/dev/null || return 0

  # Everything that decides how to undo a stop is read before the first stop:
  # a manager that cannot answer means nothing is touched and apply refuses.
  while IFS=$'\t' read -r scope service impact; do
    entry="$(maintenance_capture "$scope" "$service")" || {
      printf '\n%s\n' "apply cannot read the state of $scope:$service or the sockets that start it, so it will not stop it for you." >&2
      return 0
    }
    captured+=("$entry")
  done <<<"$units"

  printf '\n%s\n' "$(paint 1 'This update has to restart services that are protected, because stopping them interrupts work:')" >&2
  while IFS=$'\t' read -r scope service impact; do
    printf '  %s:%s -- %s.\n' "$scope" "$service" "$impact" >&2
  done <<<"$units"
  confirm 'Stop them now so the update can restart them?' || {
    printf 'Left running; nothing was changed.\n' >&2
    return 0
  }

  # From the first stop on, nothing may leave these units down: Ctrl-C and
  # termination run the EXIT trap, which starts them again.
  trap 'maintenance_on_signal 130' INT
  trap 'maintenance_on_signal 143' TERM
  for entry in "${captured[@]}"; do
    # Listed before the stop, so a stop that fails half way is still undone.
    maintenance_pending+=("$entry")
    IFS='|' read -r scope service up sockets socket_up <<<"$entry"
    stop_units="${socket_up:+$socket_up }$service"
    # shellcheck disable=SC2086 # a space-separated list of unit names.
    maintenance_run "$scope" stop $stop_units ||
      die "$EX_UNAVAILABLE" "could not stop $scope:$service; the protected services stopped so far are started again, and nothing was activated"
  done

  fresh="$(disruption_analyze "$host" "$activation" "$current" "$candidate" "$expected_user")" ||
    die "$EX_UNAVAILABLE" "the disruption analyzer did not produce a report after the stop; the stopped services are started again and nothing was activated"
  disruption_render "$fresh"
  [[ "$(jq -r '.status' <<<"$fresh")" == safe ]] ||
    die "$EX_UNAVAILABLE" "activation refused: the report is still not safe with those services stopped; they are started again and nothing was activated"
  report="$fresh"
  expected_disruption="$(jq -r '.fingerprint' <<<"$report")"
}

# mode all: the activation failed or was interrupted, the old generation still
# runs, so exactly what was running before the stop is started again. mode
# wanted: the activation succeeded, so each service and socket that was running
# comes back only if the new generation wants it and the switch did not
# already start it. A state that cannot be read is a failure to restore, never
# evidence that the unit was unwanted.
maintenance_restore() { # all|wanted
  [[ ${#maintenance_pending[@]} -gt 0 ]] || return 0
  [[ -z "$maintenance_restoring" ]] || return 0
  maintenance_restoring=1
  # A signal during recovery must not abandon the units after the current one.
  trap '' INT TERM
  local mode="$1" entry scope service up sockets socket_up unit state want
  local -a stopped=() started=() failed=() left=() running=() todo=() begin=() commands=()
  while [[ ${#maintenance_pending[@]} -gt 0 ]]; do
    entry="${maintenance_pending[0]}"
    IFS='|' read -r scope service up sockets socket_up <<<"$entry"
    stopped+=("$scope:$service")
    todo=()
    begin=()
    for unit in $socket_up; do todo+=("$unit"); done
    [[ "$up" != 1 ]] || todo+=("$service")
    for unit in "${todo[@]}"; do
      if [[ "$mode" == wanted ]]; then
        if ! state="$(maintenance_state "$scope" "$unit")"; then
          failed+=("$scope:$unit (its state could not be read)")
          commands+=("$scope|$unit")
          continue
        fi
        if [[ "$state" == 1 ]]; then
          running+=("$scope:$unit")
          continue
        fi
        want=0
        maintenance_wanted "$scope" "$unit" || want=$?
        if [[ "$want" == 1 ]]; then
          left+=("$scope:$unit")
          continue
        elif [[ "$want" != 0 ]]; then
          failed+=("$scope:$unit (it could not be read whether the new generation wants it)")
          commands+=("$scope|$unit")
          continue
        fi
      fi
      begin+=("$unit")
    done
    if [[ ${#begin[@]} -gt 0 ]]; then
      if maintenance_run "$scope" start "${begin[@]}"; then
        started+=("$scope:$service")
      else
        for unit in "${begin[@]}"; do
          failed+=("$scope:$unit")
          commands+=("$scope|$unit")
        done
      fi
    fi
    maintenance_pending=("${maintenance_pending[@]:1}")
  done
  printf '\n%s %s\n' "$(paint 1 'Protected services stopped for this update:')" "${stopped[*]}" >&2
  [[ ${#started[@]} == 0 ]] || printf '  started again: %s\n' "${started[*]}" >&2
  [[ ${#running[@]} == 0 ]] || printf '  running again after the switch: %s\n' "${running[*]}" >&2
  [[ ${#left[@]} == 0 ]] || printf '  left stopped, the new generation does not run them: %s\n' "${left[*]}" >&2
  maintenance_restoring=""
  trap - INT TERM
  if [[ ${#failed[@]} != 0 ]]; then
    printf '  %s %s\n' "$(paint '1;31' 'could not be started:')" "${failed[*]}" >&2
    for entry in "${commands[@]}"; do
      scope="${entry%%|*}"
      if [[ "$scope" == system ]]; then
        printf '    start it with: sudo systemctl start %s\n' "${entry#*|}" >&2
      else
        printf '    start it with: systemctl --user start %s\n' "${entry#*|}" >&2
      fi
    done
    return 1
  fi
}

# --- WSL CI burst --------------------------------------------------------------

wsl_ci_runtime_dir() {
  if [[ "$test_hooks" == 1 && -n "${_ATYRODE_TEST_WSL_CI_DIR:-}" ]]; then
    printf '%s\n' "$_ATYRODE_TEST_WSL_CI_DIR"
  else
    printf '/run\n'
  fi
}

# The burst marker stood in the way of an activation. Returns 0 only when a
# person agreed and the drain removed the marker.
maintenance_drain_ci() { # marker
  maintenance_attended || return 1
  printf '\n%s\n' 'CI jobs are running on this PC (WSL CI burst is on). An update switches the system under them, so the pool has to be drained first: it stops taking new jobs and waits for the busy ones.' >&2
  confirm 'Drain CI now (ci-burst off) and continue?' || return 1
  tool_exec visible ATYRODE_CI_BURST /run/current-system/sw/bin/ci-burst off || return 1
  [[ ! -e "$1" ]]
}

# --- SSH access removal --------------------------------------------------------

maintenance_confirm_ssh_removal() {
  maintenance_attended || return 0
  [[ -z "$acknowledge_ssh_removal" ]] || return 0
  local fingerprint
  fingerprint="$(jq -r '.sshRemovalFingerprint // empty' <<<"$report")"
  [[ -n "$fingerprint" ]] || return 0
  printf '\n%s\n' "$(paint 1 'This update removes SSH access to this machine:')" >&2
  jq -r '.reasons[] | "  - " + .' <<<"$report" >&2
  printf '%s\n' 'Anyone who relies on that way in will not be able to log in over SSH afterwards; keep a local console.' >&2
  if confirm 'Remove this SSH access?'; then
    acknowledge_ssh_removal="$fingerprint"
  fi
}

# --- reboot ----------------------------------------------------------------------

booted_system_link() {
  local link=/run/booted-system
  [[ "$test_hooks" != 1 || -z "${_ATYRODE_TEST_BOOTED_SYSTEM:-}" ]] || link="$_ATYRODE_TEST_BOOTED_SYSTEM"
  printf '%s\n' "$link"
}

# NixOS only: a WSL guest runs the Windows kernel, whatever its closure holds.
# A kernel that cannot be read on either side is no evidence of a difference.
maintenance_kernel_changed() { # activation
  [[ "$1" == nixos ]] || return 1
  local booted running
  booted="$(readlink -f "$(booted_system_link)/kernel" 2>/dev/null)" || return 1
  running="$(readlink -f "$(current_system_link)/kernel" 2>/dev/null)" || return 1
  [[ -n "$booted" && -n "$running" && -e "$booted" && -e "$running" && "$booted" != "$running" ]]
}

maintenance_reboot_now() {
  local systemctl
  systemctl="$(maintenance_systemctl)" || {
    printf 'atyrode: systemctl is unavailable; reboot by hand\n' >&2
    return 0
  }
  run_privileged "$systemctl" reboot
}

# Inside a supervised job the reboot is only requested: the worker records the
# job's result first and then reboots, so shutdown cannot leave a completed
# activation reported as interrupted.
maintenance_reboot_offer() { # activation
  maintenance_kernel_changed "$1" || return 0
  printf '\n%s\n' "$(paint '1;33' 'A reboot is needed to run the new kernel.')" >&2
  maintenance_attended || return 0
  confirm 'Reboot now?' || return 0
  if [[ "${apply_job_worker:-0}" == 1 ]]; then
    : >"$apply_job_directory/reboot-requested"
    printf 'Rebooting as soon as the apply result is recorded.\n' >&2
  else
    maintenance_reboot_now
  fi
}
