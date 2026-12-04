# shellcheck shell=bash
# The user service supplies the operator checkout, state path and canonical URL.
set -euo pipefail
umask 077
checkout=$1
state=$2
canonical_url=$3
mkdir -p -- "${state%/*}"
git_here() { git -C "$checkout" "$@"; }

revision=''
behind=null
rules_differ=null
publish() {
  local reason=${1:-} description=${2:-} checked temporary
  checked=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  temporary=$(mktemp "${state}.XXXXXX")
  trap 'rm -f -- "${temporary:-}"' EXIT
  jq -n --arg checked "$checked" --arg revision "$revision" --arg reason "$reason" \
    --argjson behind "$behind" --argjson rulesDiffer "$rules_differ" '
      def optional: if . == "" then null else . end;
      {checked:$checked, revision:($revision|optional), behind:$behind,
       rulesDiffer:$rulesDiffer, reason:($reason|optional)}
    ' >"$temporary"
  mv -fT -- "$temporary" "$state"
  trap - EXIT
  if [[ -n "$reason" ]]; then
    printf 'myParcelle start folder freshness is unknown: %s\n' "$description" >&2
    exit 1
  fi
}

root=$(git_here rev-parse --show-toplevel 2>/dev/null) ||
  publish checkout-missing 'the launch checkout is missing or unreadable'
[[ "$root" == "$checkout" ]] || publish checkout-missing 'not the configured checkout root'
remote=$(git_here remote get-url --all origin 2>/dev/null) ||
  publish origin-mismatch 'origin is not the canonical repository'
[[ "$remote" == "$canonical_url" ]] || publish origin-mismatch 'origin is not the canonical repository'

# Fetch the verified URL directly with one explicit refspec. Do not involve the
# index, any worktree, the operator's FETCH_HEAD, or configured pruning.
GIT_TERMINAL_PROMPT=0 timeout 60s git -C "$checkout" fetch --quiet --no-tags --no-prune \
  --no-recurse-submodules --no-write-fetch-head --no-auto-maintenance --no-write-commit-graph "$canonical_url" \
  '+refs/heads/main:refs/remotes/origin/main' 2>/dev/null ||
  publish fetch-failed 'fetch of origin/main failed'

tip=$(git_here rev-parse --verify 'refs/remotes/origin/main^{commit}' 2>/dev/null) ||
  publish rules-unreadable 'could not read origin/main'
head=$(git_here rev-parse --verify HEAD 2>/dev/null) ||
  publish rules-unreadable 'could not read HEAD'
count=$(git_here rev-list --count "$head..$tip" 2>/dev/null) ||
  publish rules-unreadable 'could not count commits behind origin/main'
upstream_rules=$(git_here rev-parse --verify "$tip:AGENTS.md" 2>/dev/null) ||
  publish rules-unreadable 'could not read upstream AGENTS.md'
local_rules=$(git_here rev-parse --verify "$head:AGENTS.md" 2>/dev/null) || local_rules=''
revision=$tip
behind=$count
rules_differ=false
[[ "$local_rules" == "$upstream_rules" ]] || rules_differ=true
publish
printf 'myParcelle start folder: %s commits behind main; AGENTS.md differs: %s\n' "$behind" "$rules_differ"
