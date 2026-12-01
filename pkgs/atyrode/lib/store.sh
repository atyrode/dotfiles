# shellcheck shell=bash
#
# How much of /nix/store nothing points at, told rather than acted on (ADR 0007).
# Cleanup stays an explicit command: a daily look records what a collection
# would reclaim and how full the disk is, and a new shell mentions it once
# either number is worth a decision. Nothing here collects, and the shell side
# reads the receipt alone, so a prompt never waits on the store.
#
# Sourced by bin/atyrode; every @substitution@ lives in that entry point.

# Worth a line in the shell: this much unreferenced store, or a disk this full.
store_notice_reclaimable_bytes=50000000000
store_notice_disk_used_pct=85

store_receipt_file() {
  printf '%s/atyrode/store.json' "${XDG_STATE_HOME:-$HOME/.local/state}"
}

# Sum of narSize over path-info JSON documents on stdin. Older nix prints an
# object keyed by store path, newer nix an array; a path it could not describe
# is null in either. Both reduce to "the elements that are objects".
store_sum_narsize() {
  jq -n '[inputs | .[] | select(type == "object") | .narSize // 0] | add // 0'
}

# Bytes a collection would free: the dead paths, described in batches. A path
# collected between the listing and the lookup is skipped; any other failure
# fails the measurement rather than reporting a smaller number as fact.
store_reclaimable_bytes() {
  local work dead batch_size=2000 path total=0
  local -a paths
  work="$(mktemp -d)"
  # shellcheck disable=SC2064 # expand now: the variable is gone when the trap fires
  trap "rm -rf '$work'" RETURN
  dead="$work/dead"
  tool_exec quiet ATYRODE_NIX_STORE nix-store --gc --print-dead >"$dead" 2>/dev/null || return 1
  while mapfile -t -n "$batch_size" paths && [[ "${#paths[@]}" -gt 0 ]]; do
    if store_describe "$work" "${paths[@]}"; then
      total=$((total + $(store_sum_narsize <"$work/out")))
      continue
    fi
    store_invalid_path "$work/err" || return 1
    # One path no longer valid spoils its batch: describe the batch path by path.
    for path in "${paths[@]}"; do
      if store_describe "$work" "$path"; then
        total=$((total + $(store_sum_narsize <"$work/out")))
      else
        store_invalid_path "$work/err" || return 1
      fi
    done
  done <"$dead"
  printf '%s\n' "$total"
}

store_describe() { # workdir path...
  local work="$1"
  shift
  tool_exec quiet ATYRODE_NIX nix path-info --json "$@" >"$work/out" 2>"$work/err"
}

# Whether the failure in this stderr file is only a path that is not in the store.
store_invalid_path() {
  grep -qiE 'not valid|invalid' "$1"
}

# Percent of the filesystem holding the store that is in use.
store_disk_used_pct() {
  local pct
  pct="$(tool_exec quiet ATYRODE_DF df -Pk /nix/store 2>/dev/null | awk 'NR == 2 { gsub("%", "", $5); print $5 }')"
  [[ "$pct" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$pct"
}

cmd_store_check() {
  local record=0 bytes pct document file directory temporary
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --record) record=1 ;;
      *) die "$EX_USAGE" "unknown store check option: $1" ;;
    esac
    shift
  done
  bytes="$(store_reclaimable_bytes)" || die 1 "could not measure the reclaimable store"
  pct="$(store_disk_used_pct)" || die 1 "could not read how full the store's filesystem is"
  document="$(jq -nc --argjson bytes "$bytes" --argjson pct "$pct" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{reclaimable_bytes: $bytes, disk_used_pct: $pct, timestamp: $at}')"
  if [[ "$record" == 1 ]]; then
    file="$(store_receipt_file)"
    directory="$(dirname "$file")"
    mkdir -p "$directory"
    temporary="$(mktemp "$directory/.store.XXXXXX")"
    printf '%s\n' "$document" >"$temporary"
    mv -f "$temporary" "$file"
  fi
  printf '%s\n' "$document"
}

# One muted line while the last look found enough to decide about. Receipt only:
# silent when there is none, when it is unreadable, or when both numbers are low.
store_shell_notice() {
  local receipt bytes pct gigabytes
  receipt="$(store_receipt_file)"
  [[ -f "$receipt" ]] || return 0
  bytes="$(jq -r '.reclaimable_bytes | select(type == "number") | floor' "$receipt" 2>/dev/null || true)"
  pct="$(jq -r '.disk_used_pct | select(type == "number") | floor' "$receipt" 2>/dev/null || true)"
  [[ "$bytes" =~ ^[0-9]+$ && "$pct" =~ ^[0-9]+$ ]] || return 0
  [[ "$bytes" -ge "$store_notice_reclaimable_bytes" || "$pct" -gt "$store_notice_disk_used_pct" ]] || return 0
  gigabytes=$(((bytes + 500000000) / 1000000000))
  printf '%s\n' "$(muted "atyrode: ~$gigabytes GB reclaimable in /nix/store (disk $pct% full) -- review: atyrode clean --dry-run; take: atyrode clean")"
}
