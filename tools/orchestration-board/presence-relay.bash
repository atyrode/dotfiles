# shellcheck shell=bash
# Source from an OMP non-PTY bash tool; this is not a standalone CLI.
orch_presence_relay() {
  local dir=${ORCH_DIR:-} board source_dir permissions recipients rows
  local -a ids=() sessions=()
  [[ $dir == /* && -d $dir && ! -L $dir ]] || {
    echo 'ORCH_DIR must be an existing absolute private directory' >&2
    return 1
  }
  dir=$(realpath -e -- "$dir") || return 1
  source_dir=$(realpath -e -- "${BASH_SOURCE[0]%/*}") || return 1
  board=$(realpath -e -- "$source_dir/../..") || return 1
  [[ $dir != "$board" && $dir != "$board/"* ]] || {
    echo 'ORCH_DIR must be outside the repository' >&2
    return 1
  }
  permissions=$(stat -c '%a' -- "$dir") || return 1
  (((8#$permissions & 077) == 0)) || {
    echo 'ORCH_DIR must be private' >&2
    return 1
  }
  [[ -f $dir/recipients.json && ! -L $dir/recipients.json ]] || return 1
  recipients=$(jq -ce '
    if type != "array" then error("expected array") else . end |
    if all(.[]; type == "object" and (keys | sort) == ["id", "sessionFile"] and
      (.id | type == "string" and test("^[a-z][a-z0-9-]*$")) and
      (.sessionFile | type == "string" and startswith("/") and (test("[\\t\\r\\n]") | not))) and
      ([.[].id] | unique | length) == length and
      ([.[].sessionFile] | unique | length) == length
    then . else error("invalid recipients") end' "$dir/recipients.json") || return 1
  rows=$(jq -r '.[] | [.id, .sessionFile] | @tsv' <<<"$recipients") || return 1
  local id session
  while IFS=$'\t' read -r id session; do
    [[ -n $id ]] || continue
    ids+=("$id")
    sessions+=("$session")
  done <<<"$rows"
  # Refuse to run unless OMP resolves its internal peer URI.
  jq -e 'type == "array"' 'agent://peers?all&json' >/dev/null || {
    echo 'OMP peer URI unavailable; refusing to run' >&2
    return 1
  }
  local baseline=0 baseline_since=''
  if [[ ! -e $dir/presence-delivery.json ]]; then
    baseline=1
    baseline_since=$(jq -er '.since | select(type == "string")' "$dir/presence.json") || return 1
  fi
  {
    printf 'startup\0'
    command fswatch -0 -l 4 --allow-overflow --fire-idle-event -e '.*' \
      -i '/presence[.]json$' -i '/presence-ack-[a-z0-9-]*[.]txt$' "$dir"
  } | {
    local current mode since saved status ack pid notice tmp result joined first=1 snapshot='' next_snapshot i
    local -a statuses=()
    while IFS= read -r -d '' _; do
      current=$(jq -er 'select((.mode == "available" or .mode == "away") and (.since | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\\.[0-9]{3}Z$"))) | [.mode, .since] | @tsv' "$dir/presence.json") || {
        echo 'Missing or invalid presence revision; relay stopped' >&2
        return 1
      }
      IFS=$'\t' read -r mode since <<<"$current"
      # Idle events close the watcher-registration gap without writing unchanged receipts.
      next_snapshot=$current
      for id in "${ids[@]}"; do
        ack=''
        [[ ! -L $dir/presence-ack-$id.txt && -f $dir/presence-ack-$id.txt ]] && ack=$(<"$dir/presence-ack-$id.txt")
        [[ $ack == "$since" ]] && next_snapshot+=$'\n'"$id"
      done
      [[ $next_snapshot == "$snapshot" ]] && continue
      saved=$(jq -c --arg since "$since" 'select(.since == $since and (.lanes | type == "array"))' "$dir/presence-delivery.json" 2>/dev/null) || saved=''
      statuses=()
      for ((i = 0; i < ${#ids[@]}; i++)); do
        id=${ids[i]}
        session=${sessions[i]}
        status=pending
        if [[ -n $saved ]]; then
          status=$(jq -r --arg id "$id" '[.lanes[] | select(.id == $id) | .status] | if length == 1 and (.[0] == "sent" or .[0] == "acknowledged" or .[0] == "unreachable") then .[0] else "pending" end' <<<"$saved") || return 1
        fi
        ack=''
        [[ ! -L $dir/presence-ack-$id.txt && -f $dir/presence-ack-$id.txt ]] && ack=$(<"$dir/presence-ack-$id.txt")
        if [[ $ack == "$since" ]]; then
          status=acknowledged
        elif [[ $status != sent && $status != acknowledged && ($first == 1 || -z $saved) ]]; then
          pid=$(jq -r --arg session "$session" 'if type != "array" then error("invalid peer roster") else [.[] | select(.sessionFile == $session and (.pid | type == "number") and (.pid > 0) and (.pid | . == floor)) | .pid] | unique | if length == 1 then .[0] else empty end end' 'agent://peers?all&json') || {
            echo 'OMP peer URI unavailable' >&2
            return 1
          }
          if [[ -z $pid ]]; then
            status=unreachable
          else
            current=$(jq -er '[.mode, .since] | @tsv' "$dir/presence.json") || return 1
            [[ $current == "$mode"$'\t'"$since" ]] || continue 2
            if ((baseline && first)) && [[ $since == "$baseline_since" ]]; then
              notice='Baseline sync, no change to ongoing priorities or question schedule. Acknowledge only.'
            else
              notice="At your next decision, reread $dir/presence.json and check whether this revision is stale. If away, advance independent work, queue unresolved questions, and ask at the end. If available, surface unresolved questions once without duplicates or implied approvals."
            fi
            if printf '%s\n' "Availability is $mode (revision $since). This is a state notice, not an approval; preserve all prior scope and independent tasks. $notice When you read this notice, write exactly $since to $dir/presence-ack-$id.txt." >"agent://$pid"; then
              status=sent
            else
              status=unreachable
            fi
          fi
        fi
        statuses+=("$status")
      done
      current=$(jq -er '[.mode, .since] | @tsv' "$dir/presence.json") || return 1
      [[ $current == "$mode"$'\t'"$since" ]] || continue
      joined=$(
        IFS=,
        printf '%s' "${statuses[*]}"
      )
      result=$(jq -cn --arg since "$since" --argjson recipients "$recipients" --arg statuses "$joined" '($statuses | if . == "" then [] else split(",") end) as $s | {since:$since, lanes:[$recipients | to_entries[] | {id:.value.id, status:$s[.key]}]}') || return 1
      tmp=$(mktemp "$dir/.presence-delivery.XXXXXXXX") || return 1
      if ! chmod 600 "$tmp" || ! printf '%s\n' "$result" >"$tmp" || ! mv -f -- "$tmp" "$dir/presence-delivery.json"; then
        rm -f -- "$tmp"
        return 1
      fi
      snapshot=$next_snapshot
      first=0
    done
    echo 'Presence watcher stopped' >&2
    return 1
  }
}
