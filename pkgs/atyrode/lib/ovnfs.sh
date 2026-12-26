# shellcheck shell=bash
#
# ovnfs checkouts: creation and safe cleanup, shared by `atyrode ovnfs` and
# `atyrode session`.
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
#
# Sets _ovnfs_only_fetched to those of them the folder holds under copies of
# remote branches alone: a fetch drops such a name, so the remote has to confirm
# them (_ovnfs_last_copies).
_ovnfs_commits_in_source() { # checkout_path source_path
  local local_only missing
  _ovnfs_only_fetched=''
  local_only="$(GIT_OPTIONAL_LOCKS=0 git -C "$1" rev-list HEAD \
    --exclude=refs/stash --exclude=refs/omp/discarded --exclude='refs/remotes/*' --all \
    --not --exclude='ovnfs/*' --remotes -- 2>/dev/null)" || return 1
  [[ -n "$local_only" ]] || return 0
  [[ -n "$2" ]] || return 1
  # --not on the command line leaves the revisions read from stdin positive.
  missing="$(GIT_OPTIONAL_LOCKS=0 git -C "$2" rev-list --max-count=1 --stdin \
    --not --exclude='refs/remotes/ovnfs/*' --all 2>/dev/null <<<"$local_only")" &&
    [[ -z "$missing" ]] || return 1
  _ovnfs_only_fetched="$(GIT_OPTIONAL_LOCKS=0 git -C "$2" rev-list --stdin \
    --not --exclude='refs/remotes/*' --all 2>/dev/null <<<"$local_only")"
}

# A checkout starts from a copy of its source folder's remote-tracking refs: the
# mirrors of other checkouts (refs/remotes/ovnfs/*) and names of branches GitHub
# may since have dropped. When the folder and GitHub no longer hold a commit
# under them, this checkout can be the last one that does.

# Repositories fetched in this run, by URL.
_ovnfs_fetched=""

_ovnfs_fetch_into() { # git_dir url source_objects
  [[ -z "$3" ]] || printf '%s\n' "$3" >"$1/objects/info/alternates" || return 1
  # --prune: a name the remote dropped holds nothing any more.
  GIT_TERMINAL_PROMPT=0 git --git-dir="$1" fetch --quiet --prune --no-tags --no-auto-gc "$2" \
    '+refs/heads/*:refs/remotes/gh/*' '+refs/pull/*/head:refs/pull/*' '+refs/tags/*:refs/tags/*' >/dev/null 2>&1 &&
    git --git-dir="$1" for-each-ref >/dev/null 2>&1
}

# A private copy of the refs URL serves now, pull request heads included, that
# borrows the folder's objects. It is refreshed beside itself and moved into
# place only when complete, so an interrupted run leaves nothing to delete; a
# copy that cannot be fetched into is made anew once. Sets _ovnfs_copy; fails
# when the remote cannot be asked.
_ovnfs_remote_copy() { # url source_objects
  local cache key next lock='' from done_=0
  # One copy per folder too: it borrows that folder's objects.
  key="$(git hash-object --stdin <<<"$1"$'\n'"$2")" || return 1
  cache="${XDG_CACHE_HOME:-$HOME/.cache}/atyrode/ovnfs-remote/$key.git"
  _ovnfs_copy="$cache"
  [[ "$_ovnfs_fetched" != *" $key "* ]] || return 0
  mkdir -p -- "${cache%/*}" || return 1
  # The kernel drops the lock with the process. macOS has no flock; there two
  # runs each build their own and the later move wins.
  if command -v flock >/dev/null; then
    exec {lock}>"$cache.lock" && flock "$lock" || return 1
    rm -rf -- "$cache".next.*
  fi
  next="$cache.next.$$"
  for from in copy nothing; do
    rm -rf -- "$next"
    if [[ "$from" == copy ]]; then
      [[ -d "$cache" ]] && cp -al -- "$cache" "$next" 2>/dev/null || continue
      find "$next" -name '*.lock' -delete
    else
      git init --quiet --bare "$next" >/dev/null 2>&1 || break
    fi
    if _ovnfs_fetch_into "$next" "$1" "$2"; then
      rm -rf -- "$cache" && mv -- "$next" "$cache" && done_=1
      break
    fi
  done
  rm -rf -- "$next"
  [[ -z "$lock" ]] || exec {lock}>&-
  ((done_)) || return 1
  _ovnfs_fetched+=" $key "
}

# Sets _ovnfs_lost to "N commits: ID ..." for those under the checkout's
# remote-tracking refs that neither a name of the source folder (remote-tracking
# ones aside) nor the remote reaches, empty when there are none. Fails when that
# cannot be told.
_ovnfs_last_copies() { # checkout_path source_path [more_tips]
  local tips names='' url objects source_objects='' left tip ref
  _ovnfs_lost=''
  tips="$(GIT_OPTIONAL_LOCKS=0 git -C "$1" for-each-ref --format='%(objectname)' refs/remotes/ 2>/dev/null)" || return 1
  tips+="${3:+$'\n'$3}"
  [[ -n "${tips//$'\n'/}" ]] || return 0
  if [[ -n "$2" ]]; then
    while read -r tip ref; do
      # The folder's remote-tracking names hold nothing for long: a fetch drops
      # a branch the remote no longer has, and removing a checkout drops its
      # mirror. The remote itself is asked below.
      [[ "$ref" == refs/remotes/* ]] || names+="^$tip"$'\n'
    done < <(GIT_OPTIONAL_LOCKS=0 git -C "$2" for-each-ref --format='%(objectname) %(refname)' 2>/dev/null)
    for ref in refs/stash refs/omp/discarded; do
      while read -r tip; do names+="^$tip"$'\n'; done < <(_ovnfs_save_ids "$2" "$ref")
    done
    source_objects="$(git -C "$2" rev-parse --path-format=absolute --git-path objects 2>/dev/null)" || source_objects=''
  fi
  left="$(GIT_OPTIONAL_LOCKS=0 git -C "$1" rev-list --ignore-missing --stdin 2>/dev/null <<<"$tips"$'\n'"$names")" || return 1
  [[ -n "$left" ]] || return 0

  url="$(git -C "$1" remote get-url origin 2>/dev/null)" || return 1
  _ovnfs_remote_copy "$url" "$source_objects" || return 1
  objects="$(git -C "$1" rev-parse --path-format=absolute --git-path objects 2>/dev/null)" || return 1
  names+="$(git --git-dir="$_ovnfs_copy" for-each-ref --format='^%(objectname)' 2>/dev/null)" || return 1
  left="$(GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects" git --git-dir="$_ovnfs_copy" rev-list --ignore-missing --stdin 2>/dev/null <<<"$tips"$'\n'"$names")" || return 1
  [[ -n "$left" ]] || return 0
  local -a lost
  mapfile -t lost <<<"$left"
  printf -v _ovnfs_lost '%d commits: %s' "${#lost[@]}" "${lost[*]:0:5}"
}

# Every name and save of a checkout, to tell whether any changed.
_ovnfs_names() { # checkout_path
  GIT_OPTIONAL_LOCKS=0 git -C "$1" for-each-ref --format='%(objectname) %(refname)' 2>/dev/null
  GIT_OPTIONAL_LOCKS=0 git -C "$1" rev-parse HEAD 2>/dev/null
  _ovnfs_save_ids "$1" refs/stash
  _ovnfs_save_ids "$1" refs/omp/discarded
}

# Every commit a log or a *_HEAD file of the checkout's git directory names:
# what an amend, a reset or a fetch left behind, under no ref.
_ovnfs_logged_ids() { # checkout_path
  local dir file id
  dir="$(GIT_OPTIONAL_LOCKS=0 git -C "$1" rev-parse --absolute-git-dir 2>/dev/null)" || return 1
  GIT_OPTIONAL_LOCKS=0 git -C "$1" rev-list --all --reflog --no-walk=unsorted 2>/dev/null || return 1
  for file in "$dir"/*HEAD; do
    [[ -e "$file" ]] || continue
    [[ -r "$file" ]] || return 1
    while read -r id _ || [[ -n "$id" ]]; do
      [[ ! "$id" =~ ^[0-9a-f]{40}$ ]] || printf '%s\n' "$id"
    done <"$file"
  done
}

# Succeeds when nothing in or about the checkout speaks for keeping it; else
# sets _ovnfs_skip_reason.
_ovnfs_keeps() { # path source_path
  local path="$1" source_path="$2" procs head_sha status_out remote_refs ignored marked git_dir aside tree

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

  # Work that `git status` does not show: an edit in a file marked to be
  # skipped or assumed unchanged (`ls-files -v`: S, or a small letter), and
  # what an unfinished rebase or merge has put aside.
  if ! marked="$(GIT_OPTIONAL_LOCKS=0 git -C "$path" ls-files -v 2>/dev/null)" ||
    ! git_dir="$(GIT_OPTIONAL_LOCKS=0 git -C "$path" rev-parse --absolute-git-dir 2>/dev/null)"; then
    _ovnfs_skip_reason="git-error"
    return 1
  fi
  if grep -q '^[S[:lower:]] ' <<<"$marked"; then
    _ovnfs_skip_reason="hidden-changes"
    return 1
  fi
  # A linked worktree has an index and a HEAD of its own, which nothing here
  # reads: a version staged there and changed again would be lost.
  for tree in "$git_dir"/worktrees/*; do
    if [[ -e "$tree" ]]; then
      _ovnfs_skip_reason="linked-worktree"
      return 1
    fi
  done
  for aside in "$git_dir"/{rebase-merge/autostash,rebase-apply/autostash,MERGE_AUTOSTASH}; do
    if [[ -e "$aside" ]]; then
      _ovnfs_skip_reason="autostash"
      return 1
    fi
  done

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

  # rev-list --stdin stops at an empty line: the list must have none.
  local more="$_ovnfs_only_fetched" logged
  if [[ -n "${_ovnfs_check_logs:-}" ]]; then
    if ! logged="$(_ovnfs_logged_ids "$path")"; then
      _ovnfs_skip_reason="logs-unreadable"
      return 1
    fi
    [[ -z "$logged" ]] || more+="${more:+$'\n'}$logged"
  fi

  # Last, as it may fetch. Not in $(...), which would forget what was fetched.
  if ! _ovnfs_last_copies "$path" "$source_path" "$more"; then
    _ovnfs_skip_reason="remote-unknown (cannot tell whether its copied refs hold the last copy of a commit)"
    return 1
  fi
  if [[ -n "$_ovnfs_lost" ]]; then
    _ovnfs_skip_reason="last copies ($_ovnfs_lost)"
    return 1
  fi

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
  local age_seconds
  _ovnfs_skip_reason=""

  if [[ -z "$id" || -z "$touched" ]]; then
    _ovnfs_skip_reason="missing-metadata"
    return 1
  fi

  # Today's templates are about to be forked. An older untouched one is rubbish
  # like any clean checkout.
  if [[ -z "${_ovnfs_templates_too:-}" && "$name" =~ $_OVNFS_TEMPLATE_NAME ]] && ((10#${BASH_REMATCH[1]} >= 10#$(date -u -d "@$now_epoch" +%Y%m%d))); then
    _ovnfs_skip_reason="template"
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

  # Names are read again once anything was fetched, which can take long; what
  # was fetched is not asked for again.
  local names fetched="$_ovnfs_fetched"
  names="$(_ovnfs_names "$path")"
  _ovnfs_keeps "$path" "$source_path" || return 1
  if [[ "$_ovnfs_fetched" != "$fetched" ]]; then
    _ovnfs_keeps "$path" "$source_path" || return 1
  fi
  if [[ "$(_ovnfs_names "$path")" != "$names" ]]; then
    _ovnfs_skip_reason="changed while inspected"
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
  # Read by _ovnfs_keeps, down the call chain.
  local _ovnfs_check_logs=''
  local -a sources=()
  while (($#)); do
    case "$1" in
      -h | --help)
        printf '%s\n' 'Usage: atyrode ovnfs clean [--dry-run] [--min-age-hours N] [--check-logs] [--source DIR]...'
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
      --check-logs)
        _ovnfs_check_logs=1
        shift
        ;;
      --source)
        [[ -n "${2:-}" ]] || die "$EX_USAGE" 'ovnfs clean: --source requires a value'
        sources+=("$2")
        shift 2
        ;;
      --source=?*)
        sources+=("${1#--source=}")
        shift
        ;;
      *)
        die "$EX_USAGE" "ovnfs clean: unknown option: $1"
        ;;
    esac
  done

  [[ "$min_age_hours" =~ ^[0-9]+$ ]] || die "$EX_USAGE" 'ovnfs clean: --min-age-hours expects a non-negative integer'

  local ovnfs listing selected now_epoch min_age_seconds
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
  selected="$(jq -nc '$ARGS.positional' --args "${sources[@]}")"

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
    jq -j --argjson sources "$selected" '
      (.checkouts // [])[]
      | select($sources == [] or (.source as $source | any($sources[]; . == $source)))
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

# --- one checkout per task, forked from the day's template -------------------
#
# The daemon keeps, in memory, a record of every ignored file (node_modules
# included) for each capture a checkout opens on; `ovnfs new --rev` makes a new
# capture every time, about 8 MB for a large JavaScript folder. Forks of one
# checkout share its capture and record. So each source folder gets one
# template per UTC day, at the then current default branch, and every checkout
# is a fork of it, moved to the branch just fetched.
#
# Nobody works in a template: its name is reserved, and it is forked only while
# nothing has written through it since it was made. A fork does not need its
# template once made.

_OVNFS_TEMPLATE_NAME='^tpl-[a-z0-9._-]*-([0-9]{8})(-[0-9]+)?$'

# What a template looked like when it was finished: its id, commit and `touched`
# time. The daemon moves `touched` with any write, ignored files and Git state
# included, and not with a read or a fork; comparing with what was recorded
# needs no clock, however long the capture took.
_ovnfs_template_record() { # template
  printf '%s/atyrode/ovnfs-templates/%s' "${XDG_STATE_HOME:-$HOME/.local/state}" "$1"
}

_ovnfs_record_template() { # ovnfs_bin template
  local record row id path touched commit
  record="$(_ovnfs_template_record "$2")"
  row="$("$1" ls --json | jq -r --arg name "$2" '.checkouts[] | select(.name == $name) | [.id, .path, .touched] | join("\u001f")')" || return 1
  IFS=$'\x1f' read -r id path touched <<<"$row"
  commit="$(GIT_OPTIONAL_LOCKS=0 git -C "$path" rev-parse --verify HEAD)" || return 1
  mkdir -p -- "${record%/*}" && printf '%s %s %s\n' "$id" "$commit" "$touched" >"$record.$$" && mv -f -- "$record.$$" "$record"
}

# Nothing wrote through it since it was finished. False too when nobody recorded
# how it looked then.
_ovnfs_template_unwritten() { # template id touched
  local id commit touched
  read -r id commit touched 2>/dev/null <"$(_ovnfs_template_record "$1")" || return 1
  [[ "$id" == "$2" && "$touched" == "$3" ]]
}

# Prints why a fork of this template would not start clean at a commit of the
# fetched branch; prints nothing when it would.
_ovnfs_template_fault() { # template path id touched root branch
  local id commit touched head status_out
  if ! read -r id commit touched 2>/dev/null <"$(_ovnfs_template_record "$1")" || [[ "$id" != "$3" ]]; then
    printf 'nothing says how it looked when made'
  elif [[ "$touched" != "$4" ]]; then
    printf 'it was written since it was made'
  elif GIT_OPTIONAL_LOCKS=0 git -C "$2" symbolic-ref --quiet HEAD >/dev/null 2>&1 ||
    ! head="$(GIT_OPTIONAL_LOCKS=0 git -C "$2" rev-parse --verify HEAD 2>/dev/null)" || [[ "$head" != "$commit" ]]; then
    printf 'its HEAD moved'
  elif ! status_out="$(GIT_OPTIONAL_LOCKS=0 git -C "$2" status --porcelain=v1 -uall 2>/dev/null)" || [[ -n "$status_out" ]]; then
    printf 'it is not a clean checkout'
  elif ! git -C "$5" merge-base --is-ancestor "$head" "refs/remotes/origin/$6" 2>/dev/null; then
    printf 'its commit is not on origin/%s' "$6"
  # A ref that HEAD does not follow moves no `touched`, and every fork would carry it.
  elif ! _ovnfs_commits_in_source "$2" "$5"; then
    printf 'a ref of it holds commits the folder lacks'
  fi
}

_ovnfs_template_prefix() { # root
  local slug
  slug="$(basename -- "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9._\n-' '-')"
  printf 'tpl-%s' "${slug:0:40}"
}

# A template copies the folder's names like any checkout, so removing one takes
# the same check as clean.
_ovnfs_remove_template() { # ovnfs_bin name id path touched source
  local _ovnfs_templates_too=1
  _ovnfs_try_remove_checkout "$1" "$2" "$3" "$4" true "$5" 0 0 "$(date -u +%s)" "$6" || return 1
  rm -f -- "$(_ovnfs_template_record "$2")"
}

# Sets _ovnfs_new_path: a fork of the day's template, else a checkout with a
# capture of its own. Never fails only because of a template, and makes at most
# one per call. Two callers at once make one: the daemon gives a name to one of
# them, and the others wait for it to be finished.
_ovnfs_open_checkout() { # ovnfs_bin root branch name new_branch
  local ovnfs="$1" root="$2" branch="$3" name="$4" new_branch="$5"
  local prefix template='' suffix listing row path source_path id touched attempt
  local made='' made_fault='' waited=0 usable=0 reason='' fault error left='' stuck

  for ((attempt = 0; attempt < 120 && ! usable; attempt++)); do
    prefix="$(_ovnfs_template_prefix "$root")-$(date -u +%Y%m%d)"
    listing="$("$ovnfs" ls --json)" || return 1
    left='' stuck=0
    # The first of PREFIX, PREFIX-2, ... that is free or usable.
    for ((suffix = 1; ; suffix++)); do
      template="$prefix"
      ((suffix == 1)) || template="$prefix-$suffix"
      row="$(jq -r --arg name "$template" '
        .checkouts[] | select(.name == $name)
        | [.path, .source, .id, .touched] | join("\u001f")
      ' <<<"$listing")" || return 1
      [[ -n "$row" ]] || break
      IFS=$'\x1f' read -r path source_path id touched <<<"$row"
      # Another folder of the same name has the template of this one.
      [[ "$source_path" -ef "$root" ]] || continue
      # Its maker may still be writing the record.
      if [[ ! -e "$(_ovnfs_template_record "$template")" ]] && ((waited < 20)); then
        waited=$((waited + 1))
        sleep 0.5
        continue 2
      fi
      fault="$(_ovnfs_template_fault "$template" "$path" "$id" "$touched" "$root" "$branch")"
      if [[ -z "$fault" ]]; then
        usable=1
        break
      fi
      reason="$fault"
      [[ "$template" != "$made" ]] || made_fault="$fault"
      if _ovnfs_template_unwritten "$template" "$id" "$touched" &&
        _ovnfs_remove_template "$ovnfs" "$template" "$id" "$path" "$touched" "$root"; then
        continue 2
      fi
      # One just as unwritten that has to stay: a fresh one would fare no better.
      ! _ovnfs_template_unwritten "$template" "$id" "$touched" || stuck=1
      left+=" $template ($fault)"
    done
    ((! usable)) || break
    [[ -z "$made" ]] && ((! stuck)) || break
    # A taken NAME would fail anyway; do not capture a template for it.
    if jq -e --arg name "$name" 'any(.checkouts[]; .name == $name)' <<<"$listing" >/dev/null; then
      say "checkout $name already exists"
      return 1
    fi
    if error="$("$ovnfs" new --rev "refs/remotes/origin/$branch" --name "$template" -- "$root" 2>&1 >/dev/null)"; then
      made="$template"
      _ovnfs_record_template "$ovnfs" "$template" || reason='how it looked when made could not be recorded'
    elif [[ "$error" == *'already exists'* ]]; then
      sleep 0.5
    else
      reason="${error##*$'\n'}"
      break
    fi
  done

  if ((usable)) && [[ -n "$new_branch" ]] &&
    GIT_OPTIONAL_LOCKS=0 git -C "$path" show-ref --verify --quiet "refs/heads/$new_branch"; then
    usable=0 reason="it has a branch $new_branch the folder has since deleted"
  fi
  if ((usable)) && _ovnfs_new_path="$("$ovnfs" fork "$template" --name "$name")"; then
    _ovnfs_new_path="${_ovnfs_new_path##*$'\n'}"
    [[ -z "$left" ]] || say "Left unused templates:$left"
    return 0
  fi
  ((! usable)) || reason="it could not be forked"
  # What was wrong with the one made now says more than an older one's.
  reason="${made_fault:-$reason}"
  say "No usable template (${reason:-none could be made})${left:+, left:$left}: opening $name on a capture of its own"
  _ovnfs_new_path="$("$ovnfs" new --rev "refs/remotes/origin/$branch" --name "$name" -- "$root")" || return 1
  _ovnfs_new_path="${_ovnfs_new_path##*$'\n'}"
}

# Best effort: remove this folder's templates of earlier days, which no fork
# needs, and the snapshots their forks left once nothing sits on them. A
# template someone wrote through is work of theirs and stays.
_ovnfs_template_gc() { # ovnfs_bin root
  local ovnfs="$1" prefix today listing name id path touched pass ids
  prefix="$(_ovnfs_template_prefix "$2")"
  today="$(date -u +%Y%m%d)"
  listing="$("$ovnfs" ls --json 2>/dev/null)" || return 0
  while IFS=$'\x1f' read -r name id path touched; do
    [[ "$name" =~ $_OVNFS_TEMPLATE_NAME && "${name%-"${BASH_REMATCH[1]}"*}" == "$prefix" ]] || continue
    ((10#${BASH_REMATCH[1]} < 10#$today)) || continue
    _ovnfs_template_unwritten "$name" "$id" "$touched" || continue
    _ovnfs_remove_template "$ovnfs" "$name" "$id" "$path" "$touched" "$2" || true
  done < <(
    jq -r --arg root "$2" '
      .checkouts[] | select(.source == $root and (.name | startswith("tpl-")))
      | [.name, .id, .path, .touched] | join("\u001f")
    ' <<<"$listing"
  )

  # Dropping one snapshot frees the one it was taken after.
  for ((pass = 0; pass < 20; pass++)); do
    listing="$("$ovnfs" ls --json 2>/dev/null)" || return 0
    ids="$(jq -r --arg prefix "$prefix-" --arg today "$today" '
      .snapshots[]
      | select(.orphan == true
          and ((.dependent_checkouts // []) | length) == 0
          and ((.dependent_snapshots // []) | length) == 0
          and (.checkout | startswith($prefix))
          and (.checkout[($prefix | length):] | test("^[0-9]{8}(-[0-9]+)?$"))
          and .checkout[($prefix | length):($prefix | length) + 8] < $today)
      | .id
    ' <<<"$listing")" || return 0
    [[ -n "$ids" ]] || return 0
    while read -r id; do
      "$ovnfs" drop "$id" >/dev/null 2>&1 || return 0
    done <<<"$ids"
  done
}

# Open checkout NAME of the repository at REPO, at its just fetched default
# branch, on a new branch when one is named. Sets ovnfs_checkout_root and
# ovnfs_checkout_path. Narrates two steps of the caller's plan:
# $ovnfs_checkout_steps.
ovnfs_checkout_steps=('Fetch the upstream default branch' 'Create an isolated checkout')
ovnfs_checkout() { # name expected_origin repo new_branch caller
  local name="$1" expected_origin="$2" repo="$3" new_branch="$4" caller="$5"
  local ovnfs root origin remote_head head_ref branch

  [[ "$name" != tpl-* ]] || die "$EX_USAGE" "$caller: tpl- names are templates; nobody works in one"
  ovnfs="$(command -v ovnfs 2>/dev/null)" || die "$EX_UNAVAILABLE" "$caller: ovnfs is not installed or not on PATH"
  root="$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null)" || die "$EX_NOINPUT" "$caller: not a Git worktree: $repo"
  ! git -C "$root" config --get ovnfs.checkout >/dev/null 2>&1 ||
    die "$EX_USAGE" "$caller: $root is a checkout; pass --repo with its source folder"
  cd -- "$root"
  origin="$(git remote get-url origin 2>/dev/null)" || die "$EX_NOINPUT" "$caller: the repository has no origin fetch URL"
  [[ "$origin" == "$expected_origin" ]] || die "$EX_DATAERR" "$caller: the origin fetch URL does not match --origin"
  ovnfs_checkout_root="$root"

  step_begin "${ovnfs_checkout_steps[0]}"
  if ! remote_head="$(run_visible git ls-remote --symref --exit-code origin HEAD)"; then
    step_fail 'could not query the default branch on origin'
    step_abandon_plan
    return "$EX_UNAVAILABLE"
  fi
  IFS=$'\t' read -r head_ref _ <<<"$remote_head"
  if [[ "$head_ref" != 'ref: refs/heads/'* ]]; then
    step_fail 'origin HEAD does not identify a default branch'
    step_abandon_plan
    return "$EX_DATAERR"
  fi
  branch="${head_ref#ref: refs/heads/}"
  # A checkout starts with a copy of the folder's branches.
  if [[ -n "$new_branch" ]] && git show-ref --verify --quiet "refs/heads/$new_branch"; then
    step_fail "branch $new_branch already exists in $root"
    step_abandon_plan
    return "$EX_DATAERR"
  fi
  # Override a narrow or custom fetch mapping; only update the tracking ref,
  # never local branches or submodules in the source repository.
  # Another fetch of this folder moving the ref at the same moment fails this one.
  local attempt fetched=0
  for attempt in 1 2 3 4 5; do
    if run_visible git fetch --no-tags --no-recurse-submodules --refmap= origin \
      "+refs/heads/$branch:refs/remotes/origin/$branch"; then
      fetched=1
      break
    fi
    sleep "$attempt"
  done
  if ((! fetched)); then
    step_fail "could not fetch origin/$branch"
    step_abandon_plan
    return "$EX_UNAVAILABLE"
  fi
  step_ok "origin/$branch"

  step_begin "${ovnfs_checkout_steps[1]}"
  if ! _ovnfs_open_checkout "$ovnfs" "$root" "$branch" "$name" "$new_branch"; then
    step_fail "ovnfs could not create checkout $name"
    return "$EX_UNAVAILABLE"
  fi
  local path="$_ovnfs_new_path" switch=(switch --quiet --detach)
  [[ -z "$new_branch" ]] || switch=(switch --quiet --no-track -c "$new_branch")
  # A fork's refs are the template's: take the tip fetched above, and nothing else.
  if ! { git -C "$path" fetch --quiet --no-tags --no-recurse-submodules --refmap= "$root" \
    "+refs/remotes/origin/$branch:refs/remotes/origin/$branch" &&
    git -C "$path" "${switch[@]}" "refs/remotes/origin/$branch"; }; then
    "$ovnfs" rm -- "$name" >/dev/null 2>&1 || true
    step_fail "could not move $name to origin/$branch"
    return "$EX_UNAVAILABLE"
  fi
  step_ok "$path"
  ovnfs_checkout_path="$path"
  _ovnfs_template_gc "$ovnfs" "$root" || true
}

cmd_ovnfs_checkout() {
  local repo=. expected_origin='' name='' new_branch=''
  while (($#)); do
    case "$1" in
      -h | --help)
        printf '%s\n' 'Usage: atyrode ovnfs checkout NAME --origin URL [--repo PATH] [--branch BRANCH]'
        return 0
        ;;
      --repo | --origin | --branch)
        [[ -n "${2:-}" ]] || die "$EX_USAGE" "ovnfs checkout: $1 requires a value"
        case "$1" in
          --repo) repo="$2" ;;
          --origin) expected_origin="$2" ;;
          --branch) new_branch="$2" ;;
        esac
        shift 2
        ;;
      -*) die "$EX_USAGE" "ovnfs checkout: unknown option $1" ;;
      *)
        [[ -z "$name" ]] || die "$EX_USAGE" 'ovnfs checkout: specify one checkout name'
        name="$1"
        shift
        ;;
    esac
  done
  [[ -n "$name" && -n "$expected_origin" ]] || die "$EX_USAGE" 'ovnfs checkout: NAME and --origin URL are required'
  plan_steps "${ovnfs_checkout_steps[@]}"
  ovnfs_checkout "$name" "$expected_origin" "$repo" "$new_branch" 'ovnfs checkout' || return $?
  printf '%s\n' "$ovnfs_checkout_path"
}

cmd_ovnfs() {
  local action="${1:-}"
  case "$action" in
    checkout)
      shift
      cmd_ovnfs_checkout "$@"
      ;;
    clean)
      shift
      cmd_ovnfs_clean "$@"
      ;;
    -h | --help | help)
      printf '%s\n' 'Usage: atyrode ovnfs clean [--dry-run] [--min-age-hours N] [--check-logs] [--source DIR]...' \
        '       atyrode ovnfs checkout NAME --origin URL [--repo PATH] [--branch BRANCH]'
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
