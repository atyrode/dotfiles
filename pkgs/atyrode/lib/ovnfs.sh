# shellcheck shell=bash
#
# Safe ovnfs checkout cleanup shared by `atyrode ovnfs clean` and `atyrode session`.
#
# Sourced by bin/atyrode; every @substitution@ lives in that entry point.

# Populated by _ovnfs_try_remove_checkout so callers can report why a checkout
# was retained without parsing stderr.
_ovnfs_skip_reason=""

_ovnfs_daemon_alive() { # ovnfs_bin
  # Refuse to trigger daemon autostart (which can stall behind ovnfs-guard).
  OVNFS_NO_AUTOSTART=1 "$1" status >/dev/null 2>&1
}

_ovnfs_age_seconds() { # rfc3339_timestamp now_epoch
  local touched="$1" now_epoch="$2"
  jq -nr --arg ts "$touched" --argjson now "$now_epoch" '
    ($ts | sub("\\.[0-9]+"; "") | fromdateiso8601) as $t
    | $now - $t
  ' 2>/dev/null
}

# The tip of REF and every entry of its reflog. Fails when the repository has no
# such ref or cannot be read.
_ovnfs_save_ids() { # repo_path ref
  GIT_OPTIONAL_LOCKS=0 git -C "$1" rev-parse --verify --quiet "$2" 2>/dev/null &&
    GIT_OPTIONAL_LOCKS=0 git -C "$1" rev-list --walk-reflogs "$2" -- 2>/dev/null
}

# Saved work lives outside branches, in the reflog of one ref: stashes, and what
# the git guard saves before a command discards it (refs/omp/discarded). A
# checkout starts from a copy of its source folder's .git, saves included, and
# the source's ref moves on; only its reflog still lists a copied save.
# True when REF is absent, or the source still lists every one of its saves.
_ovnfs_saves_in_source() { # checkout_path source_path ref
  local own theirs commit state=0
  # 2: there is no such ref. A broken one, or one git cannot read, is not known.
  GIT_OPTIONAL_LOCKS=0 git -C "$1" show-ref --exists "$3" >/dev/null 2>&1 || state=$?
  ((state != 2)) || return 0
  ((state == 0)) && [[ -n "$2" ]] || return 1
  own="$(_ovnfs_save_ids "$1" "$3")" || return 1
  theirs="$(_ovnfs_save_ids "$2" "$3")" || return 1
  while IFS= read -r commit; do
    [[ $'\n'"$theirs"$'\n' == *$'\n'"$commit"$'\n'* ]] || return 1
  done <<<"$own"
}

# Ignored content that is written again by any run, so losing it loses nothing.
# Every other ignored file, in an unknown folder included, may be the checkout's
# own, which removal would destroy silently. One list, kept narrow:
#  - dependency, build output and tool caches;
#  - var/tsgo, the TypeScript (tsgo) build cache;
#  - in test-results/, only the receipts and logs of a check of one commit
#    (gate.json, gate/*.log, verify-receipt.json): any run writes them again and
#    Playwright wipes the folder. Pictures, traces and notes there are own.
_ovnfs_rebuildable=()
for _ovnfs_name in node_modules dist .cache __pycache__ .pytest_cache .mypy_cache \
  .ruff_cache .turbo .next .nuxt .gradle .direnv; do
  _ovnfs_rebuildable+=(-o -type d -name "$_ovnfs_name" -o -path "*/$_ovnfs_name/*")
done
# Those names count anywhere but under var/ and test-results/, where scripts
# write what they are told to, a folder called dist included.
_ovnfs_rebuildable=(
  "(" "${_ovnfs_rebuildable[@]:1}" ")" ! -path './var/*' ! -path './test-results/*' -o
  -path ./var/tsgo -o -path './var/tsgo/*' -o
  -type f -path ./test-results/gate.json -o
  -type f -path ./test-results/verify-receipt.json -o
  -type f -path './test-results/gate/*.log' ! -path './test-results/gate/*/*'
)
unset _ovnfs_name

# One NUL-terminated line for each file and link under START..., outside the
# rebuildable list: a file's size and modification time, a link's target.
_ovnfs_file_lines() { # root start...
  cd -- "$1" || return 1
  shift
  find "$@" \( "${_ovnfs_rebuildable[@]}" \) -prune -o \
    \( -type f -printf 'f\t%s\t%T@\t%p\0' -o -type l -printf 'l\t%l\t%p\0' \)
}

# Ignored files the checkout holds and its source folder does not: prints
# "N files, SIZE" when there are some. A checkout starts as a copy, so an
# untouched file has the source's size and modification time; no file is opened.
# Without a source, every one of them counts. Fails when that cannot be told.
_ovnfs_own_ignored() { # checkout_path source_path
  local entry line size count=0 bytes=0
  local -a entries=() starts=() held=() lines=() own=()

  mapfile -d '' -t entries < <(GIT_OPTIONAL_LOCKS=0 git -C "$1" ls-files -z --others --ignored --exclude-standard --directory 2>/dev/null)
  wait "$!" || return 1
  ((${#entries[@]})) || return 0
  for entry in "${entries[@]}"; do
    entry="./${entry%/}"
    starts+=("$entry")
    if [[ -n "$2" && (-e "$2/$entry" || -L "$2/$entry") ]]; then
      held+=("$entry")
    fi
  done

  mapfile -d '' -t lines < <(_ovnfs_file_lines "$1" "${starts[@]}" 2>/dev/null)
  wait "$!" || return 1
  ((${#lines[@]})) || return 0
  # What the source cannot list stays on the checkout's side.
  mapfile -d '' -t own < <(
    LC_ALL=C comm -z -23 \
      <(printf '%s\0' "${lines[@]}" | LC_ALL=C sort -z) \
      <(if ((${#held[@]})); then _ovnfs_file_lines "$2" "${held[@]}" 2>/dev/null | LC_ALL=C sort -z; fi)
  )
  wait "$!" || return 1

  for line in "${own[@]}"; do
    count=$((count + 1))
    if [[ "$line" == f$'\t'* ]]; then
      size="${line#f$'\t'}"
      bytes=$((bytes + ${size%%$'\t'*}))
    fi
  done
  ((count)) || return 0
  printf '%d files, %s' "$count" "$(numfmt --to=iec --suffix=B "$bytes")"
}

# Commits of HEAD or of any ref (branches, tags and the rest) that no
# remote-tracking branch holds are the checkout's own unless a ref of the source
# folder reaches them, as it does for what the copy started with.
# refs/remotes/ovnfs/* name other checkouts and go away with them, so they hold
# nothing on either side. The saves are compared by reflog, not here.
_ovnfs_commits_in_source() { # checkout_path source_path
  local local_only missing
  local_only="$(GIT_OPTIONAL_LOCKS=0 git -C "$1" rev-list HEAD \
    --exclude=refs/stash --exclude=refs/omp/discarded --exclude='refs/remotes/*' --all \
    --not --exclude='ovnfs/*' --remotes -- 2>/dev/null)" || return 1
  [[ -n "$local_only" ]] || return 0
  [[ -n "$2" ]] || return 1
  # --not on the command line leaves the revisions read from stdin positive.
  missing="$(GIT_OPTIONAL_LOCKS=0 git -C "$2" rev-list --max-count=1 --stdin \
    --not --exclude='refs/remotes/ovnfs/*' --all 2>/dev/null <<<"$local_only")" &&
    [[ -z "$missing" ]]
}

# Remove one checkout only if it is idle, clean (tracked and untracked), has no
# stash or discarded-changes save its source folder does not list, has HEAD
# reachable from a concrete remote-tracking ref, holds no commit or ignored file
# of its own, and matches the exact (id, touched) instance reported by
# `ovnfs ls --json`. Never passes --force and never invokes `ovnfs prune`.
#
# Returns 0 when removed (or would be removed in dry-run mode), 1 when skipped
# (setting _ovnfs_skip_reason).
_ovnfs_try_remove_checkout() { # ovnfs_bin name id path is_git touched min_age_seconds dry_run now_epoch source
  local ovnfs="$1" name="$2" id="$3" path="$4" is_git="$5" touched="$6"
  local min_age_seconds="$7" dry_run="$8" now_epoch="$9" source_path="${10}"
  local age_seconds procs head_sha status_out remote_refs ignored
  _ovnfs_skip_reason=""

  if [[ -z "$id" || -z "$touched" ]]; then
    _ovnfs_skip_reason="missing-metadata"
    return 1
  fi

  if ((min_age_seconds > 0)); then
    if ! age_seconds="$(_ovnfs_age_seconds "$touched" "$now_epoch")" || [[ ! "$age_seconds" =~ ^-?[0-9]+$ ]]; then
      _ovnfs_skip_reason="unknown-age"
      return 1
    fi
    if ((age_seconds < min_age_seconds)); then
      _ovnfs_skip_reason="recent"
      return 1
    fi
  fi

  if [[ "$is_git" != true ]]; then
    _ovnfs_skip_reason="non-git"
    return 1
  fi

  if [[ ! -d "$path" ]]; then
    _ovnfs_skip_reason="missing-path"
    return 1
  fi

  if [[ ! -x "$ovnfs_procs" ]]; then
    _ovnfs_skip_reason="proc-check-unavailable"
    return 1
  fi

  if ! procs="$("$ovnfs_procs" "$path" 2>/dev/null)"; then
    _ovnfs_skip_reason="proc-check-failed"
    return 1
  fi
  if [[ -n "$procs" ]]; then
    _ovnfs_skip_reason="busy"
    return 1
  fi

  # GIT_OPTIONAL_LOCKS=0 keeps every git read from touching .git/index, which
  # would otherwise advance ovnfs's `touched` timestamp and race --if-touched.
  if ! head_sha="$(GIT_OPTIONAL_LOCKS=0 git -C "$path" rev-parse --verify HEAD 2>/dev/null)"; then
    _ovnfs_skip_reason="unknown-head"
    return 1
  fi

  if ! status_out="$(GIT_OPTIONAL_LOCKS=0 git -C "$path" status --porcelain=v1 -uall 2>/dev/null)"; then
    _ovnfs_skip_reason="git-error"
    return 1
  fi
  if [[ -n "$status_out" ]]; then
    _ovnfs_skip_reason="dirty"
    return 1
  fi

  if ! _ovnfs_saves_in_source "$path" "$source_path" refs/stash; then
    _ovnfs_skip_reason="stash"
    return 1
  fi
  if ! _ovnfs_saves_in_source "$path" "$source_path" refs/omp/discarded; then
    _ovnfs_skip_reason="discarded-saves"
    return 1
  fi

  if ! remote_refs="$(GIT_OPTIONAL_LOCKS=0 git -C "$path" for-each-ref --format='%(refname)' --contains="$head_sha" refs/remotes/ 2>/dev/null)"; then
    _ovnfs_skip_reason="git-error"
    return 1
  fi
  # Require at least one concrete remote-tracking branch (not only */HEAD).
  if [[ -z "$remote_refs" ]] || ! grep -qv '/HEAD$' <<<"$remote_refs"; then
    _ovnfs_skip_reason="unpushed"
    return 1
  fi

  if ! _ovnfs_commits_in_source "$path" "$source_path"; then
    _ovnfs_skip_reason="unpushed-branch"
    return 1
  fi

  if ! ignored="$(_ovnfs_own_ignored "$path" "$source_path")"; then
    _ovnfs_skip_reason="ignored-unknown"
    return 1
  fi
  if [[ -n "$ignored" ]]; then
    _ovnfs_skip_reason="own ignored files ($ignored)"
    return 1
  fi

  if [[ "$dry_run" == 1 ]]; then
    return 0
  fi

  if ! OVNFS_NO_AUTOSTART=1 "$ovnfs" rm --if-id "$id" --if-touched "$touched" -- "$name" >/dev/null 2>&1; then
    _ovnfs_skip_reason="rm-refused"
    return 1
  fi
  return 0
}

# Best-effort cleanup called by `atyrode session` after OMP exits. Always returns
# 0 so it never masks OMP's exit status.
ovnfs_cleanup_checkout_on_exit() { # checkout_path
  local target_path="$1" ovnfs listing now_epoch
  local name id path is_git touched source_path found=0

  ovnfs="$(command -v ovnfs 2>/dev/null)" || return 0
  if ! _ovnfs_daemon_alive "$ovnfs"; then
    say "ovnfs daemon is not running; leaving checkout $target_path"
    return 0
  fi
  if ! listing="$(OVNFS_NO_AUTOSTART=1 "$ovnfs" ls --json 2>/dev/null)"; then
    say "Could not list ovnfs checkouts; leaving checkout $target_path"
    return 0
  fi
  if ! jq -e 'type == "object" and ((.checkouts // []) | type == "array")' <<<"$listing" >/dev/null 2>&1; then
    say "Malformed ovnfs checkout listing; leaving checkout $target_path"
    return 0
  fi

  now_epoch="$(date -u +%s)"
  while IFS= read -r -d '' name &&
    IFS= read -r -d '' id &&
    IFS= read -r -d '' path &&
    IFS= read -r -d '' is_git &&
    IFS= read -r -d '' touched &&
    IFS= read -r -d '' source_path; do
    [[ "$path" == "$target_path" ]] || continue
    found=1
    if _ovnfs_try_remove_checkout "$ovnfs" "$name" "$id" "$path" "$is_git" "$touched" 0 0 "$now_epoch" "$source_path"; then
      say "Removed clean checkout $name"
    else
      say "Kept checkout $name ($_ovnfs_skip_reason); run ovnfs rm $name when done"
    fi
    break
  done < <(
    jq -j '
      (.checkouts // [])[]
      | (.name, "\u0000",
         (.id // ""), "\u0000",
         (.path // ""), "\u0000",
         (if .git == true then "true" else "false" end), "\u0000",
         (.touched // ""), "\u0000",
         (.source // ""), "\u0000")
    ' <<<"$listing"
  )

  if [[ "$found" == 0 ]]; then
    return 0
  fi
}

cmd_ovnfs_clean() {
  local dry_run=0 min_age_hours=24
  while (($#)); do
    case "$1" in
      -h | --help)
        printf '%s\n' 'Usage: atyrode ovnfs clean [--dry-run] [--min-age-hours N]'
        return 0
        ;;
      -n | --dry-run)
        dry_run=1
        shift
        ;;
      --min-age-hours)
        [[ -n "${2:-}" ]] || die "$EX_USAGE" 'ovnfs clean: --min-age-hours requires a value'
        min_age_hours="$2"
        shift 2
        ;;
      --min-age-hours=*)
        min_age_hours="${1#--min-age-hours=}"
        shift
        ;;
      *)
        die "$EX_USAGE" "ovnfs clean: unknown option: $1"
        ;;
    esac
  done

  [[ "$min_age_hours" =~ ^[0-9]+$ ]] || die "$EX_USAGE" 'ovnfs clean: --min-age-hours expects a non-negative integer'

  local ovnfs listing now_epoch min_age_seconds
  local name id path is_git touched source_path
  local removed=0 skipped=0

  ovnfs="$(command -v ovnfs 2>/dev/null)" || die "$EX_UNAVAILABLE" 'ovnfs clean: ovnfs is not installed or not on PATH'
  if ! _ovnfs_daemon_alive "$ovnfs"; then
    printf 'atyrode: ovnfs daemon is not running; nothing cleaned\n' >&2
    return 0
  fi

  if ! listing="$(OVNFS_NO_AUTOSTART=1 "$ovnfs" ls --json 2>/dev/null)"; then
    die "$EX_UNAVAILABLE" 'ovnfs clean: failed to list checkouts'
  fi
  if ! jq -e 'type == "object" and ((.checkouts // []) | type == "array")' <<<"$listing" >/dev/null 2>&1; then
    die "$EX_UNAVAILABLE" 'ovnfs clean: malformed checkout listing'
  fi

  now_epoch="$(date -u +%s)"
  min_age_seconds=$((min_age_hours * 3600))

  while IFS= read -r -d '' name &&
    IFS= read -r -d '' id &&
    IFS= read -r -d '' path &&
    IFS= read -r -d '' is_git &&
    IFS= read -r -d '' touched &&
    IFS= read -r -d '' source_path; do
    if _ovnfs_try_remove_checkout "$ovnfs" "$name" "$id" "$path" "$is_git" "$touched" "$min_age_seconds" "$dry_run" "$now_epoch" "$source_path"; then
      removed=$((removed + 1))
      if [[ "$dry_run" == 1 ]]; then
        printf 'would remove %s (id=%s touched=%s)\n' "$name" "$id" "$touched"
      else
        printf 'removed %s\n' "$name"
      fi
    else
      skipped=$((skipped + 1))
      printf 'skip %s: %s\n' "$name" "$_ovnfs_skip_reason"
    fi
  done < <(
    jq -j '
      (.checkouts // [])[]
      | (.name, "\u0000",
         (.id // ""), "\u0000",
         (.path // ""), "\u0000",
         (if .git == true then "true" else "false" end), "\u0000",
         (.touched // ""), "\u0000",
         (.source // ""), "\u0000")
    ' <<<"$listing"
  )

  if [[ "$dry_run" == 1 ]]; then
    printf 'atyrode ovnfs clean: would remove %d, skipped %d\n' "$removed" "$skipped" >&2
  else
    printf 'atyrode ovnfs clean: removed %d, skipped %d\n' "$removed" "$skipped" >&2
  fi
}

cmd_ovnfs() {
  local action="${1:-}"
  case "$action" in
    clean)
      shift
      cmd_ovnfs_clean "$@"
      ;;
    -h | --help | help)
      printf '%s\n' 'Usage: atyrode ovnfs clean [--dry-run] [--min-age-hours N]'
      return 0
      ;;
    "")
      die "$EX_USAGE" 'ovnfs: subcommand required (see atyrode ovnfs --help)'
      ;;
    *)
      die "$EX_USAGE" "ovnfs: unknown subcommand: $action (see atyrode ovnfs --help)"
      ;;
  esac
}
