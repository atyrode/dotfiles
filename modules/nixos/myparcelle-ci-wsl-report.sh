# shellcheck shell=bash
# What `ci-burst status` tells the operator in plain words, the pool's daily
# traffic ledger and the notice a new terminal shows. Sourced only by the root
# controller (and its offline test).
# shellcheck disable=SC2154 # Globals are assigned by the controller.

traffic_dir=$store_dir/traffic
# World-readable (the store directory is not): the interactive shell prints
# it in the next terminal the operator opens. Holds one or two plain lines
# and no secret; the log it names stays root-only.
notice_file=$store_dir.notice
traffic_table=myparcelle_ci_wsl

# Receipt admission is separate from historical attestation output. Only
# fixed codes cross the existing status channel; do not send fingerprints,
# command output or logs. Writers and clears share the hold lock.
record_start_block() {
  local reason=$1 slot=$2 differences=$3 file=$store_dir/start-blocked next
  [[ -z $slot ]] || file+=-$slot
  local body=$reason
  [[ -z $differences ]] || body+=$'\n'"$differences"
  if [[ -f $file && $(<"$file") == "$body" ]]; then return 0; fi
  next=$(mktemp "$file.XXXXXX") || return 1
  if ! printf '%s\n' "$body" >"$next" || ! mv -fT -- "$next" "$file"; then
    rm -f -- "$next"
    return 1
  fi
}

# A stop retires a receipt-blocked start, but is not proof of repair.
cancel_start_blocks() {
  local file=$store_dir/start-blocked
  local -a slots=("$file"-[1-4])
  if [[ -f $file || -f ${slots[0]} ]]; then
    record_start_block cancelled '' '' || return 1
    rm -f -- "${slots[@]}"
  fi
}

start_report() {
  local reason=clear detail file
  # Prioritize actual slot refusals over the older pool-level attempt.
  for file in "$store_dir"/start-blocked-[1-4] "$store_dir/start-blocked"; do
    [[ -f $file ]] || continue
    if ! { IFS= read -r reason <"$file"; } 2>/dev/null; then reason=deferred; fi
    break
  done
  if [[ $1 == *'; operator hold=yes;'* && $reason != cancelled ]]; then reason=deferred; fi
  case $reason in
    clear | deferred | cancelled) ;;
    stale) detail='the saved isolation receipt does not match the live policy (even if the last attestation passed)' ;;
    missing) detail='the isolation receipt is missing' ;;
    invalid) detail='the isolation receipt is invalid' ;;
    unreadable) detail='the live isolation policy could not be read' ;;
    *) reason=deferred ;;
  esac
  printf 'Receipt admission: %s\n' "$reason"
  if [[ $reason == cancelled ]]; then
    printf 'A stop cancelled the receipt-blocked start or restore; this does not verify the receipt.\n'
  fi
  if [[ -n ${detail:-} ]]; then
    printf 'Start or restore blocked: %s.\n' "$detail"
    printf 'Check the active isolation policy at the local WSL console. If the receipt is missing, invalid, or no longer matches, run sudo ci-burst attest. Preserve any intentional hold.\n'
  fi
}

# Bytes the host guard counted, "down down_dropped up up_dropped": what the
# ceilings let through (really delivered) and what they dropped instead.
traffic_counters() {
  nft -j list counters table inet "$traffic_table" 2>/dev/null | jq -r '
    [.nftables[] | select(has("counter")) | .counter | {(.name): .bytes}] | add // {}
    | [.pool_down // 0, .pool_down_dropped // 0, .pool_up // 0, .pool_up_dropped // 0] | map(tostring) | join(" ")'
}

# Adds what the counters gained since the last sample to today's ledger. The
# nft counters restart from zero whenever the table is replaced (an apply, a
# boot), so a lower reading is a new baseline, not negative traffic.
traffic_sample() {
  local lock current last day file i
  local -a now before total
  install -d -m 0700 "$traffic_dir"
  exec {lock}>"$traffic_dir/.lock"
  flock "$lock"
  current=$(traffic_counters) || current=
  [[ -n $current ]] || return 0
  read -ra now <<<"$current"
  last="0 0 0 0"
  [[ ! -s $traffic_dir/last ]] || last=$(<"$traffic_dir/last")
  read -ra before <<<"$last"
  day=$(date +%F)
  file=$traffic_dir/$day
  total=(0 0 0 0)
  [[ ! -s $file ]] || read -ra total <"$file"
  for i in 0 1 2 3; do
    if ((now[i] >= before[i])); then total[i]=$((total[i] + now[i] - before[i])); else total[i]=$((total[i] + now[i])); fi
  done
  printf '%s\n' "${total[*]}" >"$file.next"
  mv -f -- "$file.next" "$file"
  printf '%s\n' "$current" >"$traffic_dir/last.next"
  mv -f -- "$traffic_dir/last.next" "$traffic_dir/last"
  # Keep five weeks.
  find "$traffic_dir" -maxdepth 1 -name '20??-??-??' -mtime +35 -delete
  flock -u "$lock"
  exec {lock}>&-
}

human_bytes() {
  awk -v b="$1" 'BEGIN {
    if (b >= 1e9) printf "%.2f GB", b / 1e9
    else if (b >= 1e6) printf "%.1f MB", b / 1e6
    else if (b >= 1e3) printf "%.0f kB", b / 1e3
    else printf "%d B", b
  }'
}

human_age() {
  local s=$1
  if ((s < 90)); then
    printf '%d s' "$s"
  elif ((s < 5400)); then
    printf '%d min' "$(((s + 30) / 60))"
  elif ((s < 172800)); then
    printf '%d h %d min' "$((s / 3600))" "$((s % 3600 / 60))"
  else printf '%d days' "$((s / 86400))"; fi
}

# The notice for the next terminal: a failed or stuck post-apply attestation.
# Anything else removes it.
write_notice() {
  local line=$1 next
  case $line in
    'attest: FAIL at '* | 'attest: WAITING'*)
      next=$(mktemp "$notice_file.XXXXXX")
      chmod 0644 "$next"
      {
        if [[ $line == 'attest: FAIL at '*': drain before attestation; jobs may still be running;'* ]]; then
          printf 'WSL CI: the apply drain failed; jobs may still be running.\n'
          printf '  %s\n' "${line#attest: }"
          printf '  Run: ci-burst status. Retry apply to drain, or use ci-burst off to stop immediately and abandon any remaining jobs.\n'
        elif [[ $line == 'attest: FAIL at '*'dev-01 PC registrar unreachable'* && $line != *'retry stopped'* ]]; then
          printf 'WSL CI: the last attestation could not reach dev-01'\''s PC registrar to check previous runner registrations. The pool is OFF and HELD; no job runs on this PC.\n'
          printf '  %s\n' "${line#attest: }"
          printf '  Run: ci-burst status      Once dev-01 is reachable over the fleet overlay, run the attestation again.\n'
        elif [[ $line == 'attest: FAIL at '* ]]; then
          printf 'WSL CI: the attestation after your last apply FAILED. The pool is OFF and HELD; no job runs on this PC.\n'
          printf '  %s\n' "${line#attest: }"
          printf '  Run: ci-burst status      After fixing it: sudo ci-burst attest --release-hold\n'
        elif [[ $line == 'attest: WAITING: dev-01 PC registrar unreachable'* ]]; then
          printf 'WSL CI: the attestation after your last apply is waiting for dev-01'\''s PC registrar; the pool stays off until it passes.\n'
          printf '  %s\n' "${line#attest: }"
          printf '  It retries by itself, a bounded number of times, while that apply is pending. Run: ci-burst status\n'
        else
          printf 'WSL CI: waiting for a Windows session to attest the last apply; the pool stays off until it passes.\n'
          printf '  It retries by itself at your next Windows sign-in. Run: ci-burst status\n'
        fi
      } >"$next"
      mv -f -- "$next" "$notice_file"
      ;;
    *) rm -f -- "$notice_file" ;;
  esac
}

# Plain-words report, on stderr after the machine-readable first line.
# Arguments: the burst_status line, the attest result line (may be empty).
plain_report() {
  local line=$1 result=$2 mode active held configured headline why last stamp age restore_failure
  local -a today
  if [[ $line =~ ^WSL\ burst\ (.*):\ ([0-9]+)\ active\ slots\;\ operator\ hold=(yes|no)\;\ configured\ slots=([0-9]+)$ ]]; then
    mode=${BASH_REMATCH[1]} active=${BASH_REMATCH[2]} held=${BASH_REMATCH[3]} configured=${BASH_REMATCH[4]}
  else
    mode=unknown active=0 held=no configured=0
  fi
  case $mode in
    on)
      headline="ON: $active of $configured slot services active locally"
      why='it was switched on and nothing holds it'
      [[ $held == no ]] || why='an operator hold is set, so no new job starts; running ones finish'
      ;;
    draining)
      headline='DRAINING: finishing the jobs that are running, then switching off'
      case $result in
        'attest: RUNNING'*) why='the attestation after your last apply is draining the pool first; it attests and switches the pool back on by itself if it passes' ;;
        'attest: FAIL at '*': drain before attestation; jobs may still be running;'*)
          headline='DRAINING: jobs may still be running'
          why='the apply drain failed; retry apply or run ci-burst off to stop immediately'
          ;;
        *) why='someone ran ci-burst off, or an apply is under way' ;;
      esac
      ;;
    off)
      if [[ $held == yes ]]; then
        headline='OFF and HELD: no job runs on this PC'
        case $result in
          'attest: RUNNING'*) why='an attestation is running now; it releases its hold by itself if it passes' ;;
          'attest: FAIL at '*': drain before attestation; jobs may still be running;'*)
            why='the last apply drain failed; retry apply to finish the update'
            ;;
          'attest: FAIL at '*'retry stopped'*)
            why='the attestation stopped retrying because the apply, the operator hold or the pool changed; the pool stays off until an attestation passes'
            ;;
          'attest: FAIL at '*'dev-01 PC registrar unreachable'*)
            why='the last attestation could not reach dev-01'\''s PC registrar to check previous runner registrations; the pool stays off until an attestation passes'
            ;;
          'attest: FAIL'*) why='the last attestation FAILED; the pool stays off until one passes (sudo ci-burst attest --release-hold)' ;;
          'attest: WAITING: dev-01 PC registrar unreachable'*)
            why='the attestation after your last apply could not reach dev-01'\''s PC registrar; it retries by itself, a bounded number of times, while that apply is pending'
            ;;
          'attest: WAITING'*) why='the attestation is waiting for a Windows session; it retries at the next Windows sign-in' ;;
          *) why='an operator hold is set; ci-burst on at the PC console releases it and starts the pool' ;;
        esac
      else
        headline='OFF: no job runs on this PC'
        why='nothing holds it; the controller or ci-burst on switches it on once the isolation attestation is current'
      fi
      ;;
    *)
      headline="NOT RUNNING ($mode)"
      why='the job store is not mounted; ci-burst on prepares it'
      ;;
  esac
  printf 'Pool: %s.\n  Why: %s.\n' "$headline" "$why" >&2
  if [[ $result == *'; restoring the pool failed: '* ]]; then
    restore_failure=${result#*; restoring the pool failed: }
    result=${result%%; restoring the pool failed: *}
  fi
  # The stamp ends at its `Z`: a FAIL line goes on with `: PHASE`, which is no part of it.
  if [[ $result =~ ^attest:\ (PASS|FAIL)\ at\ ([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z) ]]; then
    last=${BASH_REMATCH[1]} stamp=${BASH_REMATCH[2]}
    [[ $last == PASS ]] && last=PASSED || last=FAILED
    if stamp=$(date -u -d "${stamp/T/ }" +%s 2>/dev/null); then
      age=$(($(date +%s) - stamp))
      printf 'Last attestation: %s %s ago (%s).\n' "$last" "$(human_age "$age")" "${result#attest: }" >&2
    else
      printf 'Last attestation: %s (%s).\n' "$last" "${result#attest: }" >&2
    fi
  elif [[ -n $result ]]; then
    printf 'Last attestation: %s.\n' "${result#attest: }" >&2
  else
    printf 'Last attestation: none recorded since the last apply.\n' >&2
  fi
  if [[ -n ${restore_failure:-} ]]; then
    printf 'Last automatic restore: failed (%s). A past PASS does not guarantee that the receipt still matched at restore time.\n' \
      "$restore_failure" >&2
  fi
  traffic_sample 2>/dev/null || :
  if [[ -s $traffic_dir/$(date +%F) ]]; then read -ra today <"$traffic_dir/$(date +%F)"; else today=(0 0 0 0); fi
  printf 'Traffic today (%s): %s downloaded, %s uploaded (delivered, after the ceilings; they also held back %s of downloads and %s of uploads).\n' \
    "$(date +%F)" "$(human_bytes "${today[0]}")" "$(human_bytes "${today[2]}")" \
    "$(human_bytes "${today[1]}")" "$(human_bytes "${today[3]}")" >&2
  printf 'Ceilings: %s Mbit/s down, %s Mbit/s up, shared by all slots and the image fetch together.\n' \
    "$WSL_CI_DOWN_MBIT" "$WSL_CI_UP_MBIT" >&2
}
