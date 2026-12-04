# shellcheck shell=bash
# The user service supplies the operator checkout, state path and canonical URL.
set -euo pipefail
umask 077
checkout=$1
state=$2
canonical_url=$3
mkdir -p -- "${state%/*}"
# Ignore inherited repository paths/config overrides before touching the cache.
while IFS= read -r name; do unset "$name"; done < <(git rev-parse --local-env-vars)
unset GIT_NAMESPACE
export GIT_TERMINAL_PROMPT=0 GIT_OPTIONAL_LOCKS=0
git_here() { GIT_NO_LAZY_FETCH=1 git --no-replace-objects -C "$checkout" "$@"; }
cache="${state%.json}.git"
git_cache() { git --no-replace-objects --git-dir="$cache" "$@"; }

revision=''
rules=''
head=''
repository=''
behind=null
rules_differ=null
publish() {
  local reason=${1:-} description=${2:-} checked temporary
  # Age from the start of the observation, not the end of a delayed fetch.
  checked=$started
  temporary=$(mktemp "${state}.XXXXXX")
  trap 'rm -f -- "${temporary:-}"' EXIT
  jq -n --arg checked "$checked" --arg revision "$revision" --arg repository "$repository" \
    --arg rules "$rules" --arg head "$head" --arg reason "$reason" \
    --argjson behind "$behind" --argjson rulesDiffer "$rules_differ" '
      if $reason != "" then {checked:$checked, reason:$reason}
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
root=$(git_here rev-parse --show-toplevel 2>/dev/null) ||
  publish checkout-missing 'the launch checkout is missing or unreadable'
[[ "$root" == "$checkout" ]] || publish checkout-missing 'not the configured checkout root'
remote=$(git_here remote get-url --all origin 2>/dev/null) ||
  publish origin-mismatch 'origin is not the canonical repository'
[[ "$remote" == "$canonical_url" ]] || publish origin-mismatch 'origin is not the canonical repository'

common=$(git_here rev-parse --path-format=absolute --git-common-dir 2>/dev/null) ||
  publish checkout-missing 'could not identify the launch repository'
observed_repository=$(stat -Lc '%d:%i' "$common" 2>/dev/null) ||
  publish checkout-missing 'could not identify the launch repository'
# Capture local diagnostics before fetching. None of these commands writes to
# the checkout, including if this path is replaced while a fetch is in progress.
objects=$(git_here rev-parse --path-format=absolute --git-path objects 2>/dev/null) ||
  publish checkout-missing 'could not identify the launch object directory'
head=$(git_here rev-parse --verify 'HEAD^{commit}' 2>/dev/null) ||
  publish rules-unreadable 'could not read launch HEAD'
local_rules=$(git_here rev-parse --verify "$head:AGENTS.md" 2>/dev/null) || local_rules=''

# The only destination is the observer-owned bare repository. Do not fetch
# against the launch repo, even if its tracking refs or fetch refspecs look safe.
[[ ! -L "$cache" && ! "$cache" -ef "$common" ]] ||
  publish fetch-failed 'observer repository is not separate from the launch repository'
git_cache init --quiet --bare --template= 2>/dev/null ||
  publish fetch-failed 'could not initialize the observer repository'
ref=refs/heads/main
if git_cache symbolic-ref --quiet "$ref" >/dev/null 2>&1; then
  publish fetch-failed 'observer main is not a direct reference'
fi
timeout 90s git --no-replace-objects --git-dir="$cache" fetch --quiet --no-tags --no-prune \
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
current_common=$(git_here rev-parse --path-format=absolute --git-common-dir 2>/dev/null) ||
  publish checkout-missing 'the launch repository changed during the fetch'
[[ $(stat -Lc '%d:%i' "$current_common" 2>/dev/null) == "$observed_repository" ]] ||
  publish checkout-missing 'the launch repository changed during the fetch'
alternate=$(jq -Rn --arg path "$objects" '$path')
count=$(GIT_ALTERNATE_OBJECT_DIRECTORIES="$alternate" git_cache rev-list --count "$head..$tip" 2>/dev/null) ||
  publish rules-unreadable 'could not count commits behind canonical main'
revision=$tip
rules=$upstream_rules
repository=$observed_repository
behind=$count
rules_differ=false
[[ "$local_rules" == "$rules" ]] || rules_differ=true
publish
printf 'myParcelle start folder: %s commits behind main; AGENTS.md differs: %s\n' "$behind" "$rules_differ"
