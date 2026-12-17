# shellcheck shell=bash
# Host-wide admission drain for a CI host's runner slots (see
# ./myparcelle-ci-drain.nix, which prepends the variables used below: flag,
# api, repository, token_file, systemctl_bin, runner_log, state_root,
# runtime_root, poll, start_wait and the slots array).
#
#   on      create the drain flag, then, for each slot holding a minted runner
#           that GitHub does not report busy, ask GitHub to delete that
#           registration. Once GitHub accepts, and the slot's own runner log
#           shows no job reached it first, the slot is stopped. A slot running
#           a job is left to finish. The flag stops later starts: each slot's
#           ExecCondition (./myparcelle-ci-host.nix) refuses to start while it
#           exists, including the automatic restart after a job.
#   off     remove the flag and start the slots the drain left inactive.
#   status  the flag and one line per slot.
#   wait    block until every slot is inactive, or the timeout passes.
#
# The token reaches curl on stdin only (never argv, environment or a file);
# nothing here prints it or a GitHub response body.
#
# shellcheck disable=SC2154
prog=myparcelle-ci-drain
flag_dir=$(dirname "$flag")

say() { printf '%s: %s\n' "$prog" "$*"; }
warn() { printf '%s: %s\n' "$prog" "$*" >&2; }
die() {
  warn "$*"
  exit 2
}

usage() {
  cat <<'EOF'
Usage: myparcelle-ci-drain on | off | status | wait [--timeout SECONDS]

  on      Stop admitting jobs: set the drain flag, delete the idle slots'
          runner registrations at GitHub and stop those slots. A slot running
          a job is left to finish; once it ends, the slot does not start again
          while the flag is set (a manual start or restart is skipped too).
  off     Remove the flag and start the slots the drain left inactive.
  status  Whether the drain is set, and each slot's state.
  wait    Block until every slot is inactive (default timeout 3600 seconds).

Run as root. Exit status: 0 done, 1 not drained (a slot could not be drained, or
the wait timed out), 2 refused before any change (usage, token, lock).
EOF
}

slot_unit() { printf 'myparcelle-ci-runner-%s.service' "$1"; }

has_lease() { [[ -e $state_root/myparcelle-ci-slot-$1/lease ]]; }

token_readable() { [[ -r $token_file && -s $token_file ]]; }

# One on/off at a time: off during an on would restart slots the on is stopping.
lock() {
  install -d -m 0755 "$flag_dir"
  exec 9>"$flag_dir/lock"
  flock -n 9 || die "another on or off is running"
}

# github METHOD RUNNER_ID: sets code (the HTTP status, 000 without an answer) and
# body (never printed). The Authorization header is written to curl's stdin by
# a shell builtin, so the token is in no argv or environment.
github() {
  local response
  response=$(printf 'Authorization: Bearer %s\n' "$(<"$token_file")" |
    curl -q --silent --show-error --max-time 30 -H @- -X "$1" \
      -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
      --write-out '\n%{http_code}' \
      "$api/repos/$repository/actions/runners/$2") || response=$'\n000'
  code=${response##*$'\n'}
  body=${response%$'\n'*}
}

# runner_busy RUNNER_ID: sets busy to yes or no; fails unless GitHub says so.
runner_busy() {
  github GET "$1"
  [[ $code == 200 ]] || return 1
  case $(jq -r '.busy' <<<"$body" 2>/dev/null || true) in
    true) busy=yes ;;
    false) busy=no ;;
    *) return 1 ;;
  esac
}

# inspect SLOT: sets phase and detail, and rid when a runner is registered.
#   down        no process of the slot (inactive, or failed)
#   restarting  between jobs: its next start meets the flag's condition
#   starting    starting up, no registration minted yet
#   registered  minted a runner (idle or running a job)
#   unknown     detail says why
inspect() {
  local slot=$1 out key value active=unknown sub=unknown dir id
  phase=unknown detail='' rid=''
  if ! out=$("$systemctl_bin" show --property=ActiveState --property=SubState "$(slot_unit "$slot")"); then
    detail="systemctl could not read $(slot_unit "$slot")"
    return 0
  fi
  while IFS='=' read -r key value; do
    case $key in
      ActiveState) active=$value ;;
      SubState) sub=$value ;;
    esac
  done <<<"$out"
  case $active in
    inactive | failed)
      phase=down
      return 0
      ;;
    deactivating)
      phase=restarting
      return 0
      ;;
    activating)
      if [[ $sub == auto-restart ]]; then
        phase=restarting
        return 0
      fi
      ;;
    active | reloading) ;;
    *)
      detail="unit is $active ($sub)"
      return 0
      ;;
  esac
  dir=$runtime_root/myparcelle-ci-runner-$slot
  if [[ -e $dir && ! (-r $dir && -x $dir) ]]; then
    detail="runner registration unreadable (run as root)"
    return 0
  fi
  if [[ ! -s $dir/runner-id ]]; then
    if [[ $active == activating ]]; then
      phase=starting
    else
      detail="unit is $active ($sub) without a runner registration"
    fi
    return 0
  fi
  id=$(<"$dir/runner-id") || {
    detail="runner registration unreadable (run as root)"
    return 0
  }
  if [[ ! $id =~ ^[1-9][0-9]*$ ]]; then
    detail="runner registration is not a runner id"
    return 0
  fi
  phase=registered
  rid=$id
}

errors=0

# job_started SLOT: 0 when the slot's runner log shows a job reached it (the
# Worker process starts only for a job, as myparcelle-ci-job-weight.sh relies
# on), 1 when it does not, 2 when the log cannot be read.
job_started() {
  local log
  log=$("$runner_log" "$1") || return 2
  if grep -q -e '^\[WORKER ' -e 'Running job: ' <<<"$log"; then
    return 0
  fi
  return 1
}

# drain_registered SLOT RUNNER_ID: the only place a slot is stopped. A runner
# GitHub reports busy is never deleted. 2xx from GitHub to the deletion is the
# only proof the registration was removed, and even then the slot is stopped
# only if its own runner log shows no job reached it first: GitHub has been seen
# accepting the removal of a runner that had just been given one. Anything else
# leaves the unit alone. The removal is remembered in the flag directory, so
# `on` can be repeated when the slot could not be stopped (GitHub then answers
# 404 for the id).
drain_registered() {
  local slot=$1 id=$2 marker refused rc=0
  marker=$flag_dir/removed-$slot
  if [[ -s $marker && $(<"$marker") == "$id" ]]; then
    say "slot $slot: runner $id was removed from GitHub by an earlier on"
  else
    if ! runner_busy "$id"; then
      warn "slot $slot: GitHub answered HTTP $code reading runner $id; left running"
      errors=$((errors + 1))
      return 0
    fi
    if [[ $busy == yes ]]; then
      say "slot $slot: running a job (runner $id is busy); not removed, it does not start again once the job ends"
      return 0
    fi
    github DELETE "$id"
    if [[ $code != 2?? ]]; then
      refused=$code
      if runner_busy "$id" && [[ $busy == yes ]]; then
        say "slot $slot: running a job (GitHub refused to remove runner $id, HTTP $refused); it does not start again once the job ends"
      else
        warn "slot $slot: GitHub answered HTTP $refused removing runner $id and does not report it busy; left running"
        errors=$((errors + 1))
      fi
      return 0
    fi
    printf '%s\n' "$id" >"$marker"
  fi
  job_started "$slot" || rc=$?
  case $rc in
    0)
      warn "slot $slot: a job reached runner $id before GitHub removed it; left running to finish (it may fail)"
      ;;
    1)
      if "$systemctl_bin" stop "$(slot_unit "$slot")"; then
        rm -f "$marker"
        say "slot $slot: runner $id removed from GitHub; slot stopped"
      else
        warn "slot $slot: runner $id removed from GitHub but stopping the unit failed"
        errors=$((errors + 1))
      fi
      ;;
    *)
      warn "slot $slot: runner $id removed from GitHub but its log cannot be read to rule out a job; left running, run on again"
      errors=$((errors + 1))
      ;;
  esac
}

cmd_on() {
  local slot pending next deadline
  token_readable || die "$token_file is not readable: cannot remove registrations; nothing changed"
  lock
  install -d -m 0755 "$flag_dir"
  : >"$flag"
  say "drain flag set: no slot starts again"
  pending=("${slots[@]}")
  deadline=$((SECONDS + start_wait))
  while ((${#pending[@]})); do
    next=()
    for slot in "${pending[@]}"; do
      inspect "$slot"
      case $phase in
        down) say "slot $slot: already inactive" ;;
        restarting) say "slot $slot: between jobs; its next start is refused while the flag is set" ;;
        starting) next+=("$slot") ;;
        registered) drain_registered "$slot" "$rid" ;;
        *)
          warn "slot $slot: $detail"
          errors=$((errors + 1))
          ;;
      esac
    done
    pending=("${next[@]}")
    ((${#pending[@]})) || break
    if ((SECONDS >= deadline)); then
      for slot in "${pending[@]}"; do
        warn "slot $slot: still starting, no registration to remove yet; run on again"
        errors=$((errors + 1))
      done
      break
    fi
    sleep "$poll"
  done
  if ((errors)); then
    warn "not drained: $errors slot(s) need attention (the flag stays set); run on again or status"
    exit 1
  fi
  say "drained: every slot is inactive or finishing its job; wait blocks until none runs"
}

cmd_off() {
  local slot
  lock
  rm -f "$flag" "$flag_dir"/removed-*
  say "drain flag removed"
  for slot in "${slots[@]}"; do
    inspect "$slot"
    case $phase in
      down)
        if has_lease "$slot"; then
          say "slot $slot: quarantined (lease present); not started"
        elif "$systemctl_bin" start --no-block "$(slot_unit "$slot")"; then
          say "slot $slot: started"
        else
          warn "slot $slot: start failed"
          errors=$((errors + 1))
        fi
        ;;
      unknown)
        warn "slot $slot: $detail"
        errors=$((errors + 1))
        ;;
      *) say "slot $slot: already running" ;;
    esac
  done
  if ((errors)); then
    exit 1
  fi
}

cmd_status() {
  local slot state
  if [[ -e $flag ]]; then echo "drain: on"; else echo "drain: off"; fi
  for slot in "${slots[@]}"; do
    inspect "$slot"
    case $phase in
      down)
        if has_lease "$slot"; then
          state=quarantined
        elif [[ -e $flag ]]; then
          state=inactive-by-drain
        else
          state=inactive
        fi
        ;;
      restarting) state=restarting ;;
      starting) state=starting ;;
      registered)
        if ! token_readable; then
          state="other (token unreadable: run as root)"
        elif runner_busy "$rid"; then
          if [[ $busy == yes ]]; then state='running-job'; else state='idle-registered'; fi
        else
          state="other (GitHub answered HTTP $code for runner $rid)"
        fi
        ;;
      *) state="other ($detail)" ;;
    esac
    echo "slot $slot: $state"
  done
}

cmd_wait() {
  local timeout=3600 slot deadline running
  while (($#)); do
    case $1 in
      --timeout)
        [[ ${2:-} =~ ^[0-9]+$ ]] || die "--timeout needs a number of seconds"
        timeout=$2
        shift 2
        ;;
      *) die "unknown argument for wait: $1" ;;
    esac
  done
  deadline=$((SECONDS + timeout))
  while :; do
    [[ -e $flag ]] || die "the drain flag is not set: no slot would ever become inactive; run on first"
    running=()
    for slot in "${slots[@]}"; do
      inspect "$slot"
      [[ $phase == down ]] || running+=("$slot")
    done
    if ((${#running[@]} == 0)); then
      say "every slot is inactive"
      return 0
    fi
    if ((SECONDS >= deadline)); then
      warn "timed out after ${timeout}s; not yet inactive: ${running[*]}"
      exit 1
    fi
    sleep "$poll"
  done
}

(($#)) || {
  usage >&2
  exit 2
}
command=$1
shift
case $command in
  on | off | status)
    (($# == 0)) || die "$command takes no arguments"
    case $command in
      on) cmd_on ;;
      off) cmd_off ;;
      status) cmd_status ;;
    esac
    ;;
  wait) cmd_wait "$@" ;;
  -h | --help | help) usage ;;
  *)
    usage >&2
    exit 2
    ;;
esac
