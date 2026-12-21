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
# Runs and jobs go only through the dedicated read command. Only the runner
# list and the shared single-runner read/delete use the host's runner token,
# passed to curl on stdin. No response body or transport diagnostics are logged.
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

# One host budget, but separate quota observations: the runner account cannot
# replenish the reader's allowance (or vice versa).
load_budget() {
  local stamp
  hour=$(($(date +%s) / 3600))
  if [[ -s $run_dir/budget ]]; then
    read -r stamp charged app_calls runner_calls <"$run_dir/budget" || return 1
    [[ $stamp != "$hour" ]] || return 0
  fi
  charged=0
  app_calls=0
  runner_calls=0
}

charge() {
  load_budget || return 1
  if [[ $1 == app ]]; then
    app_calls=$((app_calls + 1))
  else
    runner_calls=$((runner_calls + 1))
  fi
  printf '%s %s %s %s\n' "$hour" "$((charged + 1))" "$app_calls" "$runner_calls" >"$run_dir/budget"
}

# A mint requires current observations for both sources. A list can establish
# a missing observation; surplus cleanup never spends the reader's quota.
budget_allows() {
  local now=$1 purpose=${2:-list} source remaining reset pending
  load_budget || return 1
  if ((charged >= budget_abort)); then
    refresh_error="budget: $budget_abort calls this hour"
    return 1
  fi
  runner_remaining=0
  runner_reset=0
  runner_observed=no
  for source in app runner; do
    [[ $purpose != removal || $source != app ]] || continue
    remaining=0
    reset=0
    pending=
    if [[ -s $run_dir/ratelimit-$source ]]; then
      read -r remaining reset pending <"$run_dir/ratelimit-$source" || return 1
    fi
    if ((now >= reset)); then
      if [[ $purpose == mint ]]; then
        refresh_error="quota: $source observation unavailable"
        return 1
      fi
      continue
    fi
    if ((remaining <= floor_remaining)); then
      refresh_error="quota: $source at or below the floor until the reset"
      return 1
    fi
    if [[ $source == runner ]]; then
      runner_remaining=$remaining
      runner_reset=$reset
      if [[ -z $pending ]]; then
        runner_observed=yes
      elif [[ $purpose == mint ]]; then
        refresh_error="quota: runner observation unavailable"
        return 1
      fi
    fi
  done
}

# The next response may be lost, malformed or lack rate headers. Keep the
# last known reset and reserve one point before I/O, even across timer runs.
# This estimate can restrict further calls but cannot authorize a mint or
# stand in for fresh quota evidence. A valid 304 refunds the reservation.
reserve_runner_point() {
  if ((runner_reset == 0)); then
    # Cold start or expired observation: admit a single discovery request.
    # Without a new observation, wait one full GitHub core quota window
    # from that attempt, not just until the next wall-clock hour.
    printf '0 %s pending\n' "$(($(date +%s) + 3600))" >"$run_dir/ratelimit-runner"
    return
  fi
  printf '%s %s pending\n' "$((runner_remaining - 1))" "$runner_reset" >"$run_dir/ratelimit-runner"
}

runner_header_rules='
  def header: if . == null then null else select(length == 1) | .[0] end;
  def quota: header | if . == null then null else select(test("\\A[0-9]{1,10}\\z")) | tonumber end;
  def limits: {remaining: (.["x-ratelimit-remaining"] | quota), reset: (.["x-ratelimit-reset"] | quota)};
'

# request KIND ARG TAG: only the runner inventory goes to GitHub from here.
# Record its quota even on refusal or malformed body: stale cleanup must
# observe a low quota reported by the failed refresh. Curl appends status
# and headers after record separators, independently of the response body.
request() {
  local kind=$1 arg=$2 tag=$3
  local -a conditional=()
  if [[ $kind != runners ]]; then
    timeout --kill-after=1 "$call_seconds" "$read_command" "$kind" "$arg" "$tag" </dev/null 8>&-
    return
  fi
  [[ $tag == - ]] || conditional=(-H "If-None-Match: $tag")
  printf 'Authorization: Bearer %s\n' "$(<"$token_file")" |
    curl -q --silent --max-time "$call_seconds" -H @- \
      -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
      "${conditional[@]}" --write-out $'\036%{http_code}\036%{header_json}' \
      "$api/repos/$repository/actions/runners?per_page=100" |
    jq -Rsrc "$runner_header_rules"'
      split("\u001e")
      | (.[-1] | fromjson) as $headers
      | ($headers | limits) as $rate
      | (if $rate.remaining != null and $rate.reset != null then "\($rate.remaining) \($rate.reset)" else "" end),
        (select(length == 3 and (.[1] == "200" or (.[1] == "304" and .[0] == "")))
         | $rate + {status: (.[1] | tonumber),
             etag: ($headers.etag | header | if . == null then "" else . end),
             body: (if .[1] == "200" then (.[0] | fromjson) else null end)})' |
    {
      local left reset_at
      read -r left reset_at || return 1
      if [[ -n $left ]] && ((reset_at > $(date +%s))); then
        printf '%s %s\n' "$left" "$reset_at" >"$run_dir/ratelimit-runner" || return 1
      fi
      cat
    }
}

# Apply the same checks to a cached body before sending its validator. The
# shell sees only a validated ASCII tag (base64 for the reader), never an
# arbitrary response field. A 384-byte tag encodes to at most 512 characters.
# $kind is bound by jq.
# shellcheck disable=SC2016
list_rules='
  def valid_tag: type == "string" and length <= 384
    and (. == "" or test("\\A(W/)?\"[!#-~]*\"\\z"));
  def wire_tag: if . == "" then "-" elif $kind == "runners" then . else @base64 end;
  def text: type == "string" and length > 0 and (test("\\p{Cc}") | not);
  def id: type == "number" and (tostring | test("\\A[1-9][0-9]{0,15}\\z"));
  def count: type == "number" and (tostring | test("\\A(0|[1-9][0-9]{0,9})\\z"));
  def page: type == "array" and length <= 100;
  def distinct_ids: length == (unique_by(.id) | length);
  def valid_body:
    if $kind == "runs" then
      keys == ["workflow_runs"] and (.workflow_runs | page and distinct_ids and all(
        keys == ["display_title","event","head_branch","head_sha","id","path"]
        and (.id | id) and (.head_sha | test("\\A[0-9a-f]{40}\\z"))
        and ([.event,.path,.head_branch,.display_title] | all(text))))
    elif $kind == "jobs" then
      keys == ["jobs"] and (.jobs | page and all(
        keys == ["conclusion","labels","name","status"] and (.name | text)
        and (.status | IN("queued","in_progress","completed","waiting","requested","pending"))
        and (.labels | type == "array" and all(text))
        and (.conclusion == null or (.conclusion | text))))
    else
      .total_count == (.runners | length) and (.runners | page and distinct_ids and all(
        (.id | id) and (.name | text) and (.busy | type == "boolean")
        and (.labels | type == "array" and all(.name | text))))
    end;
'

# fetch KIND [ARG]: a conditional request is usable only with its own complete
# body. Keep body and validator together, replacing them atomically on a 200.
fetch() {
  local kind=$1 arg=${2:-} source=app tag=- key tmp=$run_dir/reply.$$ status remaining reset now
  case $kind in
    runs) [[ $arg == queued || $arg == in_progress ]] || return 1 ;;
    jobs) [[ $arg =~ ^[1-9][0-9]{0,15}$ ]] || return 1 ;;
    runners) source=runner ;;
    *) return 1 ;;
  esac
  now=$(date +%s)
  if ((now - refresh_started >= call_deadline)); then
    refresh_error="deadline: the refresh took too long"
    return 1
  fi
  budget_allows "$now" || return 1
  if [[ $source == app && ! -x $read_command ]] || [[ $source == runner && ! -s $token_file ]]; then
    refresh_error="$kind: access unavailable"
    return 1
  fi
  key=$kind${arg:+_}$arg
  used+=("$key")
  fetch_body=$run_dir/body-$key
  # GitHub can omit both quota headers on an inventory 304. Without a
  # current observation, spend this call on an unconditional inventory
  # instead of getting stuck with a validator that cannot refresh quota.
  if [[ -s $fetch_body && ($source == app || $runner_observed == yes) ]]; then
    tag=$(jq -ser --arg kind "$kind" "$list_rules"'
      select(length == 1) | .[0]
      | select(.status == 200 and (.etag | valid_tag) and (.body | valid_body))
      | .etag | wire_tag' "$fetch_body" 2>/dev/null) || {
      rm -f "$fetch_body"
      refresh_error="$kind: invalid cached response"
      return 1
    }
  fi
  if [[ $source == runner ]]; then
    reserve_runner_point || return 1
  fi
  if ! request "$kind" "$arg" "$tag" 2>/dev/null |
    jq -sce --arg kind "$kind" --arg tag "$tag" "$list_rules"'
      select(length == 1) | .[0]
      | select(keys == ["body","etag","remaining","reset","status"] and (.status | count) and (.etag | valid_tag))
      | select(((.remaining | count) and (.reset | count and . > 0))
          or ($kind == "runners" and .status == 304 and .remaining == null and .reset == null))
      | select((.status == 200 and (.body | valid_body))
          or (.status == 304 and .body == null and $tag != "-"
              and (.etag == "" or (.etag | wire_tag) == $tag)))
      | if $kind == "runners" and .status == 200 then
          .body |= {total_count, runners: [.runners[] | {id,name,busy,labels:[.labels[] | {name}]}]}
        else . end' >"$tmp" 2>/dev/null; then
    rm -f "$tmp"
    refresh_error="$kind: read failed"
    charge "$source"
    return 1
  fi
  read -r status remaining reset < <(jq -r '[.status,.remaining,.reset] | @tsv' "$tmp") || return 1
  if [[ $status == 304 ]]; then
    rm -f "$tmp"
    if [[ -z $remaining ]]; then
      # Only the runner API can omit both; the reader handles this upstream.
      remaining=$runner_remaining
      reset=$runner_reset
      printf '%s %s\n' "$remaining" "$reset" >"$run_dir/ratelimit-runner" || return 1
    fi
  else
    charge "$source" || return 1
    mv "$tmp" "$fetch_body" || return 1
  fi
  if [[ $source == app ]]; then
    printf '%s %s\n' "$remaining" "$reset" >"$run_dir/ratelimit-app" || return 1
  fi
  if ((remaining <= floor_remaining || reset <= $(date +%s))); then
    refresh_error="quota: $source at or below the floor or observation expired"
    return 1
  fi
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
  if ! runs_json=$(jq -sc '[.[].body.workflow_runs[]] | unique_by(.id)' "$queued" "$running" 2>/dev/null); then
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
     | {id, head_sha, display_title, on: ($assignment == "all" or ((.head_sha[-1:]) | test("[02468ace]")))}]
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
  # Stay within five calls without treating a partial view as all demand.
  if ! jq -e '[.[] | select(.on)] | length <= 2' <<<"$qualifying" >/dev/null; then
    record_failure "$now" "jobs: too many qualifying runs"
    return 0
  fi
  while IFS=$'\t' read -r id sha title; do
    on_runs+=("$id"$'\t'"$title")
  done < <(jq -r '.[] | select(.on) | [.id, .head_sha, .display_title] | @tsv' <<<"$qualifying")
  for run in "${on_runs[@]}"; do
    id=${run%%$'\t'*}
    title=${run#*$'\t'}
    width=$(sed -E 's/.*suite shards: ([234])\)$/\1/' <<<"$title")
    if ! fetch jobs "$id"; then
      record_failure "$now" "${refresh_error:-jobs: unreadable}"
      return 0
    fi
    if ! summary=$(jq -c --argjson q "$q_json" --argjson n "$n_json" --argjson width "$width" --arg mode "$mode" '
      def labs: [.labels[] | ascii_downcase];
      def fits($set): (labs | index("self-hosted") != null) and ((labs - $set) | length == 0);
      .body.jobs as $jobs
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
      [.body.runners[]
       | {id, name, busy, labels: [.labels[] | .name | ascii_downcase]}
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
  for f in "$run_dir"/body-*; do
    [[ -e $f ]] || continue
    key=${f##*-}
    [[ " ${used[*]} " == *" $key "* ]] || rm -f "$f"
  done
  return 0
}

# A failure suppresses retries for the cache window but immediately revokes the
# last signal as evidence for either a mint or a rank-based removal.
# Cache hits skip SSH, not the reader's local key gate. Emergency and expiry
# cleanup do not rely on this evidence and remain possible without the key.
fresh_signal() {
  (($1 >= 0 && $1 <= fresh_seconds)) &&
    jq -e 'has("error") and .error == null and .at == .ok_at' "$cache" >/dev/null &&
    [[ -x $read_command ]] &&
    timeout --kill-after=1 "$call_seconds" "$read_command" --check-key </dev/null >/dev/null 2>&1 8>&-
}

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
  [[ $mode != off ]] || return 0
  is_switchable "$slot" || return 0
  [[ ! -e $emergency_flag && ! -e $drain_flag ]] || return 0
  [[ -x $read_command ]] || {
    note_change "no release-first reader available: registering normally"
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
  if ! fresh_signal "$age"; then
    note_change "release-first signal $(cache_value '.error // "unavailable"'), last good ${age}s ago: registering normally"
    return 0
  fi
  # The final inventory read, or another slot's removal since the snapshot,
  # may have spent the last available call.
  if ! budget_allows "$now" mint; then
    note_change "release-first ${refresh_error:-budget unavailable}: registering normally"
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
  [[ ! -e $emergency_flag && ! -e $drain_flag ]] || return 0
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

# The shared removal protocol calls github for each leg, including the busy
# re-read after a refusal. Only the initial busy GET may establish an unknown
# quota. Every later leg requires usable headers from the previous request.
# Never change an observed DELETE status: even with no headers, a 2xx means
# the registration is gone and the post-delete log check must still run.
github() {
  local step=$removal_step now remaining reset
  removal_step=blocked
  [[ $step != blocked ]] || return 1
  now=$(date +%s)
  budget_allows "$now" removal || return 1
  if [[ ($step != initial || $1 != GET) && $runner_observed != yes ]]; then
    return 1
  fi
  reserve_runner_point || return 1
  charge runner || return 1
  runner_http "$@" 2>/dev/null
  read -r remaining reset < <(jq -er "$runner_header_rules"'
    limits | select(.remaining != null and .reset != null) | [.remaining,.reset] | @tsv
  ' <<<"$runner_headers" 2>/dev/null) || return 0
  ((reset > $(date +%s))) || return 0
  printf '%s %s\n' "$remaining" "$reset" >"$run_dir/ratelimit-runner" || return 0
  removal_step=next
}

# surplus_reason SLOT ID: prints why the idle release-first runner is surplus and
# returns 0, or returns 1. Read the same locked snapshot as the refresh.
surplus_reason() {
  local slot=$1 id=$2 now ok_at armed=0 base rank want demand prearm
  if [[ -e $emergency_flag ]]; then
    printf 'the emergency flag is set'
    return 0
  fi
  [[ -s $cache ]] || return 1
  now=$(date +%s)
  ok_at=$(cache_value '.ok_at // 0')
  [[ ! -s $run_dir/armed-$slot ]] || armed=$(<"$run_dir/armed-$slot")
  base=$ok_at
  ((armed > base)) && base=$armed
  if ((base > 0 && now - base > stale_seconds)); then
    printf 'no signal for %ss' $((now - base))
    return 0
  fi
  fresh_signal "$((now - ok_at))" || return 1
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
  [[ $mode != off && -s $token_file ]] || return 0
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
  if [[ ! -e $emergency_flag ]]; then
    refresh_signal
  fi
  why=$(surplus_reason "$slot" "$id") || return 0
  # The drain's lock only covers the removal and the restart: holding it
  # through the log read and the refresh would make `drain on` refuse.
  install -d -m 0755 "$drain_dir"
  exec 9>"$drain_dir/lock"
  flock -n 9 || return 0
  [[ ! -e $drain_flag ]] || return 0
  # Keep the refresh lock across admission, charging and the full removal.
  # Systemd must not inherit it when the runner starts again.
  removal_step=initial
  remove_runner "$slot" "$id" yes
  unlock_refresh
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
  load_budget
  echo "calls charged this hour: $charged of $budget_abort (reader $app_calls, runner $runner_calls)"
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
