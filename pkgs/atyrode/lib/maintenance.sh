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

# Protected units stopped by this run and not yet started again, as
# "scope|service|socket socket". Whatever is still listed when the process
# exits for any reason is started again by apply_exit_cleanup.
maintenance_pending=()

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

# The socket units that activate a service. Stopping only the service would
# let the next connection start it again under the update.
maintenance_sockets() { # scope service
  local triggers
  triggers="$(maintenance_query "$1" show --property=TriggeredBy --value -- "$2" 2>/dev/null)" || return 0
  tr ' ' '\n' <<<"$triggers" | grep -E '\.socket$' | tr '\n' ' ' | sed 's/ $//' || true
}

# "scope<TAB>service<TAB>impact" for each protected unit this activation would
# stop, restart or reload -- and only when that is the whole refusal: nothing
# unknown, no scope violation, no SSH removal, no unit that cannot be drained
# without cutting the operator off, and no manager this account cannot reach.
maintenance_protected_units() { # report
  jq -r --arg me "$(actual_user)" '
    . as $r
    | [$r.effects[] | select(.protected and (.action == "stop" or .action == "restart" or .action == "reload"))] as $hit
    | select($r.status == "blocked"
        and ($r | has("sshRemovalFingerprint") | not)
        and ($hit | length) > 0
        and ([$r.effects[] | select(.action == "unknown")] | length) == 0
        and ($r.reasons | length) == ($hit | length)
        and all($r.reasons[]; test(" is a protected service and this would (stop|restart|reload) it$"))
        and all($hit[]; (.scope == "system" or (.scope == "user" and ((.user // $me) == $me))) and (.drainable != false)))
    | $hit[] | [.scope, .service, .impact] | @tsv
  ' <<<"$1"
}

# The commands an operator would run themselves: appended to the refusal.
maintenance_protected_hint() { # report
  local units scope service impact sockets system_units="" user_units="" lines=""
  units="$(maintenance_protected_units "$1")" || return 0
  [[ -n "$units" ]] || return 0
  while IFS=$'\t' read -r scope service impact; do
    sockets="$(maintenance_sockets "$scope" "$service")"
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
  [[ -n "$fingerprint" && -z "$expected_disruption" && ${#scopes[@]} == 0 ]] || return 0
  printf '\nto remove this access, run: %s' \
    "$(render_argv atyrode apply "${original_args[@]}" --acknowledge-ssh-removal "$fingerprint")"
}

# Whether a person is answering and the run is meant to talk: not --json, not
# a preview, not bound to a fingerprint or a scope by automation.
maintenance_attended() {
  [[ "$json" == 0 && "$dry" == 0 && "$plan" == 0 ]] || return 1
  interactive
}

maintenance_on_signal() { # exit-status
  exit "$1"
}

# --- protected services ------------------------------------------------------

maintenance_drain_protected() {
  maintenance_attended || return 0
  [[ -z "$expected_disruption" && -z "$acknowledge_ssh_removal" && ${#scopes[@]} == 0 ]] || return 0
  local units scope service impact sockets fresh
  units="$(maintenance_protected_units "$report")" || return 0
  [[ -n "$units" ]] || return 0
  maintenance_systemctl >/dev/null || return 0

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
  while IFS=$'\t' read -r scope service impact; do
    sockets="$(maintenance_sockets "$scope" "$service")"
    # Listed before the stop, so a stop that fails half way is still undone.
    maintenance_pending+=("$scope|$service|$sockets")
    # shellcheck disable=SC2086 # sockets is a space-separated list of unit names.
    maintenance_run "$scope" stop $sockets "$service" ||
      die "$EX_UNAVAILABLE" "could not stop $scope:$service; the protected services stopped so far are started again, and nothing was activated"
  done <<<"$units"

  fresh="$(disruption_analyze "$host" "$activation" "$current" "$candidate" "$expected_user")" ||
    die "$EX_UNAVAILABLE" "the disruption analyzer did not produce a report after the stop; the stopped services are started again and nothing was activated"
  disruption_render "$fresh"
  [[ "$(jq -r '.status' <<<"$fresh")" == safe ]] ||
    die "$EX_UNAVAILABLE" "activation refused: the report is still not safe with those services stopped; they are started again and nothing was activated"
  report="$fresh"
  expected_disruption="$(jq -r '.fingerprint' <<<"$report")"
}

maintenance_wanted() { # scope service
  local state
  state="$(maintenance_query "$1" is-enabled -- "$2" 2>/dev/null)" || return 1
  [[ "$state" == enabled* ]]
}

maintenance_running() { # scope service
  maintenance_query "$1" is-active --quiet -- "$2" 2>/dev/null
}

# mode all: the activation failed or was interrupted, the old generation still
# runs, so everything stopped is started again. mode wanted: the activation
# succeeded, so a unit comes back only if the new generation wants it and the
# switch did not already start it.
maintenance_restore() { # all|wanted
  [[ ${#maintenance_pending[@]} -gt 0 ]] || return 0
  local mode="$1" entry scope service sockets
  local -a stopped=() started=() failed=() left=()
  local pending=("${maintenance_pending[@]}")
  maintenance_pending=()
  for entry in "${pending[@]}"; do
    IFS='|' read -r scope service sockets <<<"$entry"
    stopped+=("$scope:$service")
    if [[ "$mode" == wanted ]]; then
      if maintenance_running "$scope" "$service"; then
        started+=("$scope:$service")
        continue
      fi
      if ! maintenance_wanted "$scope" "$service"; then
        left+=("$scope:$service")
        continue
      fi
    fi
    # shellcheck disable=SC2086 # sockets is a space-separated list of unit names.
    if maintenance_run "$scope" start $sockets "$service"; then
      started+=("$scope:$service")
    else
      failed+=("$scope:$service")
    fi
  done
  printf '\n%s %s\n' "$(paint 1 'Protected services stopped for this update:')" "${stopped[*]}" >&2
  [[ ${#started[@]} == 0 ]] || printf '  started again: %s\n' "${started[*]}" >&2
  [[ ${#left[@]} == 0 ]] || printf '  left stopped, the new generation does not run them: %s\n' "${left[*]}" >&2
  if [[ ${#failed[@]} != 0 ]]; then
    printf '  %s %s\n' "$(paint '1;31' 'could not be started:')" "${failed[*]}" >&2
    for entry in "${failed[@]}"; do
      scope="${entry%%:*}"
      if [[ "$scope" == system ]]; then
        printf '    start it with: sudo systemctl start %s\n' "${entry#*:}" >&2
      else
        printf '    start it with: systemctl --user start %s\n' "${entry#*:}" >&2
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
  [[ -z "$expected_disruption" && -z "$acknowledge_ssh_removal" && ${#scopes[@]} == 0 ]] || return 0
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

maintenance_reboot_offer() { # activation
  maintenance_kernel_changed "$1" || return 0
  printf '\n%s\n' "$(paint '1;33' 'A reboot is needed to run the new kernel.')" >&2
  maintenance_attended || return 0
  confirm 'Reboot now?' || return 0
  local systemctl
  systemctl="$(maintenance_systemctl)" || {
    printf 'atyrode: systemctl is unavailable; reboot by hand\n' >&2
    return 0
  }
  run_privileged "$systemctl" reboot
}
