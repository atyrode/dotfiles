# shellcheck shell=bash
# The user service supplies the launch checkout, runtime receipt and observer cache.
set -euo pipefail
umask 077
checkout=$1
state=$2
cache=$3
canonical_url=$4

# Inspect physical ancestors, including Git directories not attached to
# a working tree. A missing leaf must not hide a repository farther up.
outside_git() {
  local path=${1:-/}
  while :; do
    [[ ! -e "$path/.git" && ! -L "$path/.git" ]] || return 1
    if [[ -e "$path/HEAD" || -L "$path/HEAD" ]]; then
      [[ ! -d "$path/objects" && ! -e "$path/commondir" ]] || return 1
    fi
    if [[ -d "$path" ]]; then [[ -r "$path" && -x "$path" ]] || return 1; fi
    [[ "$path" != / ]] || break
    path=${path%/*}
    path=${path:-/}
  done
}

reject_receipt() {
  printf 'myParcelle start folder freshness is unknown: unsafe receipt location\n' >&2
  exit 1
}

# Validate the receipt directory before renaming or creating files there.
launch_path=$(realpath -m -- "$checkout") || reject_receipt
receipt_dir=$(realpath -e -- "${state%/*}") || reject_receipt
state="$receipt_dir/${state##*/}"
if [[ "$receipt_dir/" == "$launch_path/"* || -L "$state" || -L "${state}.previous" ]] ||
  ! outside_git "$receipt_dir"; then
  reject_receipt
fi

# Move previous state out of the authority path before probing anything.
# Its repository identity can still scope an unknown diagnostic.
if [[ -f "$state" ]]; then mv -fT -- "$state" "${state}.previous"; fi
previous_repository=$(jq -er '.repository | strings | select(test("^[0-9]+:[0-9]+$"))' "${state}.previous" 2>/dev/null) ||
  previous_repository=''
# Ignore inherited repository paths/config overrides before touching the cache.
while IFS= read -r name; do unset "$name"; done < <(git rev-parse --local-env-vars)
unset GIT_NAMESPACE
export GIT_TERMINAL_PROMPT=0 GIT_OPTIONAL_LOCKS=0
git_here() { GIT_NO_LAZY_FETCH=1 git --no-replace-objects "$@"; }
git_cache() { git --no-replace-objects --git-dir=. "$@"; }

revision=''
rules=''
head=''
repository=''
behind=null
rules_differ=null
publish() {
  local reason=${1:-} description=${2:-} temporary
  temporary=$(mktemp "${state}.XXXXXX")
  trap 'rm -f -- "${temporary:-}"' EXIT
  jq -n --arg checked "$started" --arg revision "$revision" --arg repository "${repository:-$previous_repository}" \
    --arg rules "$rules" --arg head "$head" --arg reason "$reason" \
    --argjson behind "$behind" --argjson rulesDiffer "$rules_differ" '
      if $reason != "" then {checked:$checked, reason:$reason}
        + (if $repository == "" then {} else {repository:$repository} end)
      else {checked:$checked, reason:null, revision:$revision, rules:$rules,
            repository:$repository, head:$head, behind:$behind, rulesDiffer:$rulesDiffer} end
    ' >"$temporary"
  mv -fT -- "$temporary" "$state"
  trap - EXIT
  if [[ -n "$reason" ]]; then
    printf 'myParcelle start folder freshness is unknown: %s\n' "$description" >&2
    exit 1
  fi
}

started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cd -P -- "$checkout" 2>/dev/null ||
  publish checkout-missing 'the launch checkout is missing or unreadable'
launch_root=$PWD
root=$(git_here rev-parse --show-toplevel 2>/dev/null) ||
  publish checkout-missing 'the launch checkout is missing or unreadable'
[[ "$root" == "$launch_root" ]] || publish checkout-missing 'not the configured checkout root'

common=$(git_here rev-parse --path-format=absolute --git-common-dir 2>/dev/null) ||
  publish checkout-missing 'could not identify the launch repository'
observed_repository=$(stat -Lc '%d:%i' "$common" 2>/dev/null) ||
  publish checkout-missing 'could not identify the launch repository'
remote=$(git_here remote get-url --all origin 2>/dev/null) ||
  publish origin-mismatch 'origin is not the canonical repository'
[[ "$remote" == "$canonical_url" ]] || publish origin-mismatch 'origin is not the canonical repository'
# Capture local diagnostics before fetching. None of these commands writes to
# the checkout, including if this path is replaced while a fetch is in progress.
objects=$(git_here rev-parse --path-format=absolute --git-path objects 2>/dev/null) ||
  publish checkout-missing 'could not identify the launch object directory'
head=$(git_here rev-parse --verify 'HEAD^{commit}' 2>/dev/null) ||
  publish rules-unreadable 'could not read launch HEAD'
local_rules=$(git_here ls-tree --format='%(objectmode) %(objecttype) %(objectname)' "$head" AGENTS.md 2>/dev/null) ||
  publish rules-unreadable 'could not inspect the launch rules tree'

# The only destination is the observer-owned bare repository. Do not fetch
# against the launch repo, even if its tracking refs or fetch refspecs look safe.
[[ ! -L "$cache" ]] || publish fetch-failed 'observer repository is a symlink'
cache=$(realpath -m -- "$cache") ||
  publish fetch-failed 'could not resolve observer storage'
if [[ "$cache/" == "$launch_path/"* || "$launch_path/" == "$cache/"* ]] ||
  ! outside_git "${cache%/*}" || [[ -e "$cache/.git" || -L "$cache/.git" ]]; then
  publish fetch-failed 'observer storage overlaps a Git checkout or directory'
fi
if ! mkdir -p -- "$cache" || ! cd -P -- "$cache"; then
  publish fetch-failed 'could not open a separate observer repository'
fi
[[ ! . -ef "$common" && ! ./objects -ef "$objects" &&
  ! -e commondir && ! -e objects/info/alternates ]] ||
  publish fetch-failed 'observer repository shares Git storage'
# Do not adopt some other bare Git directory at the exact cache path.
# An interrupted first initialization can leave an empty directory.
if [[ ! -f .atyrode-observer ]]; then
  entries=$(find . -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ||
    publish fetch-failed 'could not inspect observer storage'
  [[ -z "$entries" ]] || publish fetch-failed 'observer directory is not owned by this service'
  : >.atyrode-observer
fi
links=$(find . -type l -print -quit 2>/dev/null) ||
  publish fetch-failed 'could not inspect observer storage'
[[ -z "$links" ]] || publish fetch-failed 'observer repository contains linked storage'
git_cache init --quiet --bare --template= 2>/dev/null ||
  publish fetch-failed 'could not initialize the observer repository'
ref=refs/heads/main
if git_cache symbolic-ref --quiet "$ref" >/dev/null 2>&1; then
  publish fetch-failed 'observer main is not a direct reference'
fi
timeout 90s git --no-replace-objects --git-dir=. fetch --quiet --no-tags --no-prune \
  --no-recurse-submodules --no-write-fetch-head --no-auto-maintenance \
  "$canonical_url" "+refs/heads/main:$ref" 2>/dev/null ||
  publish fetch-failed 'fetch of canonical main failed'
tip=$(git_cache rev-parse --verify "$ref^{commit}" 2>/dev/null) ||
  publish rules-unreadable 'could not read the observed commit'
entry=$(git_cache ls-tree --format='%(objectmode) %(objecttype) %(objectname)' "$tip" AGENTS.md 2>/dev/null) ||
  publish rules-unreadable 'could not resolve upstream AGENTS.md'
[[ "$entry" =~ ^100(644|755)[[:space:]]blob[[:space:]]([a-f0-9]{40}|[a-f0-9]{64})$ ]] ||
  publish rules-unreadable 'upstream AGENTS.md is not a regular file'
upstream_rules=${BASH_REMATCH[2]}

# Only the launch status needs local history. Lend its objects to this one
# read-only walk, never to the fetch or the canonical rules lookup.
current_root=$(git_here -C "$checkout" rev-parse --show-toplevel 2>/dev/null) ||
  publish checkout-changed 'the launch repository changed during the fetch'
current_common=$(git_here -C "$checkout" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) ||
  publish checkout-changed 'the launch repository changed during the fetch'
[[ "$current_root" == "$launch_root" && $(stat -Lc '%d:%i' "$current_common" 2>/dev/null) == "$observed_repository" ]] ||
  publish checkout-changed 'the launch repository changed during the fetch'
[[ $(git_here -C "$checkout" rev-parse --verify 'HEAD^{commit}' 2>/dev/null) == "$head" &&
$(git_here -C "$checkout" remote get-url --all origin 2>/dev/null) == "$canonical_url" ]] ||
  publish checkout-changed 'the launch HEAD or origin changed during the fetch'
alternate=$(jq -Rn --arg path "$objects" '$path')
count=$(GIT_ALTERNATE_OBJECT_DIRECTORIES="$alternate" git_cache rev-list --count "$head..$tip" 2>/dev/null) ||
  publish rules-unreadable 'could not count commits behind canonical main'
revision=$tip
rules=$upstream_rules
repository=$observed_repository
behind=$count
rules_differ=false
[[ "$local_rules" == "$entry" ]] || rules_differ=true
publish
printf 'myParcelle start folder: %s commits behind main; AGENTS.md differs: %s\n' "$behind" "$rules_differ"
