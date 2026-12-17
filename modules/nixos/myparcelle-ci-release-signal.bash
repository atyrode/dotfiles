# shellcheck shell=bash
# Release-first runner registration of a CI host (tyrode-dev/myParcelle#6224; see
# ./myparcelle-ci-release-signal.nix, which prepends the variables used below,
# and docs/hosts.md § CI host release-first runners). A slot that mints a runner
# asks this helper, as root, whether the runner should register with the
# release-first labels (the pool labels a release qualification's jobs ask,
# without any `ci-01*` label) or with its normal ones. The answer is only ever a
# head start for a queued qualification: no running job is touched, the other
# routes cannot use the labels, and any doubt or error answers `normal`.
#
#   decide SLOT   prints `release` or `normal` (always exit 0). Called by the
#                 mint step of each slot, after the drain and lease gates.
#   recheck SLOT  run by the slot's transient timer every ~30 s while its
#                 release-first runner idles: removes the registration when the
#                 runner is surplus (see surplus below), through the removal
#                 protocol the drain uses.
#   disarm SLOT   stops the slot's timer (the slot's ExecStopPost).
#   status        mode, flag, the last signal, the budget and the event counts.
#
# What it calls, and nothing else: the runs list, the jobs list of a run and
# the runner list (reads, below, from one fixed list of URL templates in
# `fetch`), plus, for the removal protocol only, the single-runner read and
# delete of the host runner token. It never calls a log, artifact or any other
# endpoint. The runs and jobs reads use the host's own Actions: read token
# (signal_token_file); the runner list and the removal use the host runner token
# (token_file); each token reaches curl on stdin only, never argv, environment or
# a file, and nothing here prints either or a GitHub response body.
#
# shellcheck disable=SC2154
prog=myparcelle-ci-release-signal
emergency_flag=$state_dir/off
drain_dir=$(dirname "$drain_flag")
cache=$run_dir/signal.json
self=$0

say() { printf '%s: %s\n' "$prog" "$*" >&2; }
warn() { printf '%s: %s\n' "$prog" "$*" >&2; }
die() {
  warn "$*"
  exit 2
}

usage() {
  cat <<'EOF'
Usage: myparcelle-ci-release-signal decide SLOT | recheck SLOT | disarm SLOT | status

  decide   Print release or normal: how the slot's next runner registers.
  recheck  Remove the slot's idle release-first runner if it is surplus.
  disarm   Stop the slot's recheck timer.
  status   Mode, emergency flag, the last signal, the call budget, event counts.

Run as root. Emergency off: create /var/lib/myparcelle-ci-release-first/off.
EOF
}

# The shared removal protocol's say prints to stdout; here stdout is the answer.
slot_unit() { printf 'myparcelle-ci-runner-%s.service' "$1"; }
timer_name() { printf 'myparcelle-ci-release-first-%s' "$1"; }
is_switchable() {
  local s
  for s in "${switchable[@]}"; do [[ $s == "$1" ]] && return 0; done
  return 1
}

# note_change TEXT: a journal line when the reason a slot registers normally
# changed, not on every mint.
note_change() {
  local last=
  install -d -m 0700 "$run_dir"
  [[ ! -s $run_dir/last-reason ]] || last=$(<"$run_dir/last-reason")
  [[ $last == "$1" ]] && return 0
  printf '%s\n' "$1" >"$run_dir/last-reason"
  say "$1"
}

event() { # NAME SLOT [ID]: counted in the state directory
  install -d -m 0700 "$state_dir"
  printf '%s %s %s %s\n' "$(date +%s)" "$1" "$2" "${3:-}" >>"$state_dir/events"
  tail -n 500 "$state_dir/events" >"$state_dir/events.tmp" && mv "$state_dir/events.tmp" "$state_dir/events"
}

# --- reads -------------------------------------------------------------------

# charge: one quota-charged request. A 304 answer is free and is not counted.
charge() {
  local hour count=0 stamp=0
  hour=$(($(date +%s) / 3600))
  if [[ -s $run_dir/budget ]]; then
    read -r stamp count <"$run_dir/budget" || true
  fi
  [[ $stamp == "$hour" ]] || count=0
  printf '%s %s\n' "$hour" $((count + 1)) >"$run_dir/budget"
}

charged_this_hour() {
  local hour count=0 stamp=0
  hour=$(($(date +%s) / 3600))
  if [[ -s $run_dir/budget ]]; then
    read -r stamp count <"$run_dir/budget" || true
  fi
  [[ $stamp == "$hour" ]] && printf '%s' "$count" || printf '0'
}

# budget_allows: the per-host abort and GitHub's own remaining quota.
budget_allows() {
  local remaining reset now
  if (($(charged_this_hour) >= budget_abort)); then
    refresh_error="budget: $budget_abort calls this hour"
    return 1
  fi
  if [[ -s $run_dir/ratelimit ]]; then
    read -r remaining reset <"$run_dir/ratelimit" || true
    now=$(date +%s)
    if [[ ${remaining:-} =~ ^[0-9]+$ && ${reset:-} =~ ^[0-9]+$ ]] && ((remaining < floor_remaining && now < reset)); then
      refresh_error="quota: $remaining calls remain until the reset"
      return 1
    fi
  fi
  return 0
}

# fetch KIND [ARG]: the only function that calls a list endpoint. On success
# (200, or 304 with the stored body) it sets fetch_body to the body file. The
# templates are fixed: a run id is digits, a status one of two words.
fetch() {
  local kind=$1 arg=${2:-} url token key etag="" hdr tmp status started rate
  local -a conditional=()
  case $kind in
    runs)
      [[ $arg == queued || $arg == in_progress ]] || return 1
      url="$api/repos/$repository/actions/runs?event=workflow_dispatch&status=$arg&per_page=100"
      token=$signal_token_file
      ;;
    jobs)
      [[ $arg =~ ^[1-9][0-9]*$ ]] || return 1
      url="$api/repos/$repository/actions/runs/$arg/jobs?filter=latest&per_page=100"
      token=$signal_token_file
      ;;
    runners)
      url="$api/repos/$repository/actions/runners?per_page=100"
      token=$token_file
      ;;
    *) return 1 ;;
  esac
  started=$(date +%s)
  if ((started - refresh_started >= call_deadline)); then
    refresh_error="deadline: the refresh took too long"
    return 1
  fi
  budget_allows || return 1
  [[ -s $token ]] || {
    refresh_error="token: $token is not placed"
    return 1
  }
  key=$(printf '%s' "$url" | sha256sum | cut -c1-16)
  used+=("$key")
  [[ ! -s $run_dir/etag-$key || ! -s $run_dir/body-$key ]] || etag=$(<"$run_dir/etag-$key")
  [[ -z $etag ]] || conditional=(-H "If-None-Match: $etag")
  hdr=$run_dir/hdr.$$
  tmp=$run_dir/tmp.$$
  status=$(printf 'Authorization: Bearer %s\n' "$(<"$token")" |
    curl -q --silent --show-error --max-time "$call_seconds" -H @- \
      -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
      "${conditional[@]}" \
      --dump-header "$hdr" --output "$tmp" --write-out '%{http_code}' "$url" 2>/dev/null) || status=000
  if [[ $status != 304 ]]; then
    charge
  fi
  case $status in
    200)
      mv "$tmp" "$run_dir/body-$key"
      tr -d '\r' <"$hdr" | sed -n 's/^[Ee][Tt][Aa][Gg]: *//p' | tail -n 1 >"$run_dir/etag-$key"
      rate=$(tr -d '\r' <"$hdr" | awk 'tolower($1) == "x-ratelimit-remaining:" {r = $2} tolower($1) == "x-ratelimit-reset:" {t = $2} END {if (r != "" && t != "") print r, t}')
      [[ -z $rate ]] || printf '%s\n' "$rate" >"$run_dir/ratelimit"
      rm -f "$hdr"
      fetch_body=$run_dir/body-$key
      ;;
    304)
      rm -f "$hdr" "$tmp"
      [[ -s $run_dir/body-$key ]] || return 1
      fetch_body=$run_dir/body-$key
      ;;
    *)
      rm -f "$hdr" "$tmp"
      refresh_error="$kind: HTTP $status"
      return 1
      ;;
  esac
}

# --- the signal ----------------------------------------------------------------

lock_refresh() {
  install -d -m 0700 "$run_dir"
  exec 8>"$run_dir/refresh.lock"
  flock -w "$lock_wait" 8
}

unlock_refresh() { exec 8>&-; }

cache_value() { jq -r "$1" "$cache"; }

# record_failure TEXT: the attempt counts for the cache window; the last good
# signal and its time stay.
record_failure() {
  local now=$1 text=$2 old='{"ok_at":0}'
  [[ ! -s $cache ]] || old=$(<"$cache")
  jq -c --argjson now "$now" --arg error "$text" '.at = $now | .error = $error' <<<"$old" >"$cache.tmp" &&
    mv "$cache.tmp" "$cache"
}

# attempt_refresh: calls the three reads and writes the cache. Never fails the
# caller: an error is recorded and the signal simply ages.
attempt_refresh() {
  local now queued running runs_json qualifying run id sha title width on
  local -a on_runs=() summaries=()
  local q_json n_json runners_json summary total_demand=0 total_h=0 total_prearm=0 key f
  now=$(date +%s)
  refresh_started=$now
  refresh_error=
  used=()
  q_json=$(printf '%s\n' "${q_labels[@]}" | jq -Rn '[inputs]')
  n_json=$(printf '%s\n' "${n_labels[@]}" | jq -Rn '[inputs]')
  if ! { fetch runs queued && queued=$fetch_body &&
    fetch runs in_progress && running=$fetch_body; }; then
    record_failure "$now" "${refresh_error:-runs: unreadable}"
    return 0
  fi
  if ! runs_json=$(jq -sc '[.[].workflow_runs[]?] | unique_by(.id)' "$queued" "$running" 2>/dev/null); then
    record_failure "$now" "runs: not JSON"
    return 0
  fi
  # Qualifying: a release qualification (planner's rule, scripts/ci/runner-plan.ts
  # isReleaseQualificationRun) assigned `on`.
  qualifying=$(jq -c --arg assignment "$assignment" '
    [.[]
     | select(.event == "workflow_dispatch"
              and ((.path // "") | endswith("/check.yml"))
              and .head_branch == ("release-check/" + (.head_sha // "-"))
              and ((.display_title // "") | test("^check( full qualification)? \\(suite shards: [234]\\)$")))
     | . + {on: ($assignment == "all" or ((.head_sha[-1:]) | test("[02468ace]")))}]
    | sort_by(.id)' <<<"$runs_json") || {
    record_failure "$now" "runs: unexpected shape"
    return 0
  }
  touch "$run_dir/assigned"
  while IFS=$'\t' read -r id sha on title; do
    grep -qx "$id" "$run_dir/assigned" && continue
    printf '%s\n' "$id" >>"$run_dir/assigned"
    say "run $id (${sha:0:12}, \"$title\"): release-first $([[ $on == true ]] && echo ON || echo OFF) ($([[ $assignment == all ]] && echo 'every qualification' || echo 'head-SHA parity'))"
  done < <(jq -r '.[] | [.id, .head_sha, .on, .display_title] | @tsv' <<<"$qualifying")
  tail -n 200 "$run_dir/assigned" >"$run_dir/assigned.tmp" && mv "$run_dir/assigned.tmp" "$run_dir/assigned"
  # At most two runs' jobs are read, so a refresh stays within five calls.
  while IFS=$'\t' read -r id sha title; do
    on_runs+=("$id"$'\t'"$title")
  done < <(jq -r '[.[] | select(.on)] | .[:2] | .[] | [.id, .head_sha, .display_title] | @tsv' <<<"$qualifying")
  for run in "${on_runs[@]}"; do
    id=${run%%$'\t'*}
    title=${run#*$'\t'}
    width=$(sed -E 's/.*suite shards: ([234])\)$/\1/' <<<"$title")
    if ! fetch jobs "$id"; then
      record_failure "$now" "${refresh_error:-jobs: unreadable}"
      return 0
    fi
    if ! summary=$(jq -c --argjson q "$q_json" --argjson n "$n_json" --argjson width "$width" --arg mode "$mode" '
      def labs: [(.labels // [])[] | ascii_downcase];
      def fits($set): (labs | index("self-hosted") != null) and ((labs - $set) | length == 0);
      (.jobs // []) as $jobs
      | ([$jobs[] | select(.status == "queued" and fits($q))] | length) as $demand
      | ([$jobs[] | select(.status == "queued" and fits($n) and (fits($q) | not))] | length) as $h
      | ([$jobs[] | select((.name // "") | test("^(suite-shard( (ordinary|visual))? [1-4]|engines)$"))] | length) as $listed
      | ([$jobs[] | select(.name == "e2e-build")] | first) as $build
      | (if $mode == "prearm" and $build != null
            and ($build | labs | sort) == ["ci-shared", "linux", "self-hosted", "x64"]
            and ($build.status != "completed" or $build.conclusion == "success")
         then ([2 * $width + 1 - $listed, 0] | max) else 0 end) as $prearm
      | {demand: $demand, h: $h, prearm: $prearm}' "$fetch_body"); then
      record_failure "$now" "jobs: not JSON"
      return 0
    fi
    summaries+=("$summary")
  done
  if ! fetch runners || ! runners_json=$(jq -c --arg host "$host" '
      [(.runners // [])[]
       | {id, name, busy, labels: [(.labels // [])[] | .name | ascii_downcase]}
       | select(.labels | index("ci-release-first") != null)] as $rf
      | {idle_rf: ([$rf[] | select(.busy | not) | {id, name}] | sort_by(.id)),
         rf_host: [$rf[] | select(.name | test("^" + $host + "-[1-4]-rf-[0-9]+$"))
                   | {id, busy, slot: (.name | capture("^.*-(?<s>[1-4])-rf-[0-9]+$").s | tonumber)}]}' "$fetch_body" 2>/dev/null); then
    record_failure "$now" "${refresh_error:-runners: unreadable}"
    return 0
  fi
  for summary in "${summaries[@]}"; do
    total_demand=$((total_demand + $(jq -r .demand <<<"$summary")))
    total_h=$((total_h + $(jq -r .h <<<"$summary")))
    total_prearm=$((total_prearm + $(jq -r .prearm <<<"$summary")))
  done
  jq -c --argjson now "$now" --argjson demand "$total_demand" --argjson h "$total_h" \
    --argjson prearm "$total_prearm" --argjson qualifying "$qualifying" '
    . + {at: $now, ok_at: $now, error: null, demand: $demand, h: $h, prearm: $prearm,
         runs: [$qualifying[] | {id, on}]}' <<<"$runners_json" >"$cache.tmp" &&
    mv "$cache.tmp" "$cache"
  # Bodies of reads this refresh no longer makes.
  for f in "$run_dir"/body-* "$run_dir"/etag-*; do
    [[ -e $f ]] || continue
    key=${f##*-}
    [[ " ${used[*]} " == *" $key "* ]] || rm -f "$f"
  done
  return 0
}

# refresh_signal: under the shared lock, a fresh cache is reused; otherwise one
# refresh. The caller then judges the age of the last success itself.
refresh_signal() {
  local now at=0
  install -d -m 0700 "$run_dir"
  now=$(date +%s)
  if [[ -s $cache ]] && ! jq -e . "$cache" >/dev/null 2>&1; then
    rm -f "$cache"
  fi
  [[ ! -s $cache ]] || at=$(cache_value '.at // 0')
  if ((now - at < cache_seconds)); then
    return 0
  fi
  attempt_refresh
}

# --- decide --------------------------------------------------------------------

arm_timer() {
  local unit
  unit=$(timer_name "$1")
  # The timer only: a recheck that is mid-removal runs as the service of the same name and must finish.
  "$systemctl_bin" stop "$unit.timer" >/dev/null 2>&1 || true
  "$systemd_run_bin" --quiet --collect --unit="$unit" \
    --property=SyslogIdentifier=myparcelle-ci-release-first \
    --on-active="${timer_seconds}s" --on-unit-active="${timer_seconds}s" \
    "$self" recheck "$1" >/dev/null 2>&1 || return 1
  date +%s >"$run_dir/armed-$1"
}

disarm_timer() {
  local unit
  unit=$(timer_name "$1")
  "$systemctl_bin" stop "$unit.timer" >/dev/null 2>&1 || true
  rm -f "$run_dir/armed-$1"
}

# The decision proper. Runs in its own process (see cmd_decide): any command
# that fails ends it, and nothing but a complete decision prints `release`.
decide_inner() {
  local slot=$1 now ok_at age demand prearm h covered rf_other mints_new idle_other want cap_eff
  local mints_file=$run_dir/mints
  is_switchable "$slot" || return 0
  [[ ! -e $emergency_flag ]] || return 0
  [[ -s $signal_token_file ]] || {
    note_change "no release-first signal token placed: registering normally"
    return 0
  }
  [[ -s $token_file ]] || return 0
  lock_refresh || {
    note_change "another refresh did not finish: registering normally"
    return 0
  }
  refresh_signal
  now=$(date +%s)
  ok_at=$(cache_value '.ok_at // 0')
  age=$((now - ok_at))
  if ((age > fresh_seconds)); then
    note_change "release-first signal $(cache_value '.error // "unavailable"'), last good ${age}s ago: registering normally"
    return 0
  fi
  demand=$(cache_value '.demand')
  prearm=$(cache_value '.prearm')
  h=$(cache_value '.h')
  # Mints of this host newer than the runner list (its last success, not the
  # last attempt) are not in it yet.
  touch "$mints_file"
  awk -v since="$((now - 600))" '$1 > since' "$mints_file" >"$mints_file.tmp" && mv "$mints_file.tmp" "$mints_file"
  mints_new=$(awk -v at="$ok_at" -v slot="$slot" '$1 >= at && $2 != slot' "$mints_file" | wc -l)
  idle_other=$(jq -r --arg prefix "$host-$slot-" '[.idle_rf[] | select(.name | startswith($prefix) | not)] | length' "$cache")
  covered=$((idle_other + mints_new))
  rf_other=$(jq -r --argjson slot "$slot" '[.rf_host[] | select(.slot != $slot)] | length' "$cache")
  rf_other=$((rf_other + mints_new))
  want=$demand
  cap_eff=$cap
  if ((h > 0)); then
    # Waiting host-bound jobs of a qualification: they need normal slots, so no
    # new pre-arm and at most one release-first slot per host.
    ((cap_eff > 1)) && cap_eff=1
  else
    want=$((demand + prearm))
  fi
  if ((want - covered <= 0)); then
    return 0
  fi
  if ((rf_other >= cap_eff)); then
    note_change "release-first slots at the cap ($rf_other of $cap_eff on $host): registering normally"
    return 0
  fi
  arm_timer "$slot" || {
    note_change "could not arm the surplus timer: registering normally"
    return 0
  }
  printf '%s %s\n' "$now" "$slot" >>"$mints_file"
  say "slot $slot: release-first (queued $demand, pre-arm $prearm, host-bound waiting $h, covered $covered, release-first slots here $rf_other of $cap_eff)"
  : >"$run_dir/last-reason"
  printf 'release\n'
}

cmd_decide() {
  local slot=${1:-} decision=
  [[ $slot =~ ^[1-9][0-9]*$ ]] || die "decide needs a slot number"
  if [[ $mode != off ]]; then
    decision=$("$self" _decide "$slot") || decision=
  fi
  if [[ $decision == release ]]; then
    echo release
  else
    echo normal
  fi
}

# --- recheck -------------------------------------------------------------------

# surplus_reason SLOT ID: prints why the idle release-first runner is surplus and
# returns 0, or returns 1. Hold the shared lock around the refresh only.
surplus_reason() {
  local slot=$1 id=$2 now ok_at armed=0 base rank want demand prearm
  now=$(date +%s)
  ok_at=$(cache_value '.ok_at // 0')
  [[ ! -s $run_dir/armed-$slot ]] || armed=$(<"$run_dir/armed-$slot")
  if [[ -e $emergency_flag ]]; then
    printf 'the emergency flag is set'
    return 0
  fi
  base=$ok_at
  ((armed > base)) && base=$armed
  if ((now - base > stale_seconds)); then
    printf 'no signal for %ss' $((now - base))
    return 0
  fi
  # A refresh that merely lags is not evidence: only a fresh signal decides.
  ((now - ok_at <= fresh_seconds)) || return 1
  rank=$(jq -r --argjson id "$id" '[.idle_rf[].id] | index($id) // empty' "$cache")
  # Not in the list (not listed yet, or busy): never surplus.
  [[ -n $rank ]] || return 1
  demand=$(cache_value '.demand')
  prearm=$(cache_value '.prearm')
  want=$((demand + prearm))
  if ((rank >= want)); then
    printf 'rank %s of the idle release-first runners, queued %s, pre-arm %s' "$rank" "$demand" "$prearm"
    return 0
  fi
  return 1
}

cmd_recheck() {
  local slot=${1:-} dir id why
  [[ $slot =~ ^[1-9][0-9]*$ ]] || die "recheck needs a slot number"
  dir=$runtime_root/myparcelle-ci-runner-$slot
  if [[ ! -d $dir ]]; then
    disarm_timer "$slot"
    return 0
  fi
  [[ -s $dir/runner-id ]] || return 0
  id=$(<"$dir/runner-id")
  [[ $id =~ ^[1-9][0-9]*$ ]] || return 0
  [[ ! -e $drain_flag ]] || return 0
  local rc=0
  job_started "$slot" || rc=$?
  case $rc in
    0)
      disarm_timer "$slot"
      return 0
      ;;
    1) ;;
    *) return 0 ;;
  esac
  lock_refresh || return 0
  refresh_signal
  unlock_refresh
  why=$(surplus_reason "$slot" "$id") || return 0
  # The drain's lock only covers the removal and the restart: holding it
  # through the log read and the refresh would make `drain on` refuse.
  install -d -m 0755 "$drain_dir"
  exec 9>"$drain_dir/lock"
  flock -n 9 || return 0
  [[ ! -e $drain_flag ]] || return 0
  remove_runner "$slot" "$id" yes
  case $removal in
    removed)
      event surplus-removed "$slot" "$id"
      say "slot $slot: surplus release-first runner $id removed ($why); the slot registers again"
      disarm_timer "$slot"
      "$systemctl_bin" restart --no-block "$(slot_unit "$slot")" ||
        warn "slot $slot: runner $id removed but the unit could not be restarted"
      ;;
    removed_job)
      event removal-race "$slot" "$id"
      warn "slot $slot: a job reached runner $id before GitHub removed it ($why); left running to finish (it may fail)"
      disarm_timer "$slot"
      ;;
    removed_unreadable)
      event removal-unverified "$slot" "$id"
      warn "slot $slot: runner $id removed from GitHub but its log cannot rule out a job; left running"
      ;;
    busy | job_first)
      disarm_timer "$slot"
      ;;
    busy_refused)
      event removal-refused-busy "$slot" "$id"
      disarm_timer "$slot"
      ;;
    unreadable | refused | log_unreadable)
      warn "slot $slot: runner $id not removed ($removal${removal_code:+, HTTP $removal_code}); left running"
      ;;
  esac
}

cmd_disarm() {
  local slot=${1:-}
  [[ $slot =~ ^[1-9][0-9]*$ ]] || die "disarm needs a slot number"
  # Off hosts never armed anything: nothing to stop, and no call to systemd.
  if [[ $mode == off && ! -e $run_dir/armed-$slot ]]; then
    return 0
  fi
  disarm_timer "$slot"
}

cmd_status() {
  local now name
  now=$(date +%s)
  echo "mode: $mode (assignment: $assignment, cap: $cap, slots: ${switchable[*]})"
  if [[ -e $emergency_flag ]]; then echo "emergency flag: set"; else echo "emergency flag: not set"; fi
  if [[ -s $cache ]]; then
    echo "signal: last good $((now - $(cache_value '.ok_at // 0')))s ago, error: $(cache_value '.error // "none"')"
    echo "queued: $(cache_value .demand), pre-arm: $(cache_value .prearm), host-bound waiting: $(cache_value .h)"
    echo "idle release-first runners: $(cache_value '.idle_rf | length')"
  else
    echo "signal: none yet"
  fi
  echo "calls charged this hour: $(charged_this_hour) of $budget_abort"
  if [[ -s $state_dir/events ]]; then
    for name in surplus-removed removal-race removal-unverified removal-refused-busy; do
      echo "$name: $(awk -v n="$name" '$2 == n' "$state_dir/events" | wc -l)"
    done
  fi
}

(($#)) || {
  usage >&2
  exit 2
}
command=$1
shift
case $command in
  decide) cmd_decide "$@" ;;
  _decide) decide_inner "$@" ;;
  recheck) cmd_recheck "$@" ;;
  disarm) cmd_disarm "$@" ;;
  status) cmd_status ;;
  -h | --help | help) usage ;;
  *)
    usage >&2
    exit 2
    ;;
esac
