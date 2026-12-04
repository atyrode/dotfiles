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
repository=''
behind=null
rules_differ=null
publish() {
  local reason=${1:-} description=${2:-} checked temporary
  checked=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  temporary=$(mktemp "${state}.XXXXXX")
  trap 'rm -f -- "${temporary:-}"' EXIT
  jq -n --arg checked "$checked" --arg revision "$revision" --arg repository "$repository" \
    --arg reason "$reason" --argjson behind "$behind" --argjson rulesDiffer "$rules_differ" '
      def optional: if . == "" then null else . end;
      {checked:$checked, revision:($revision|optional), repository:($repository|optional),
       behind:$behind, rulesDiffer:$rulesDiffer, reason:($reason|optional)}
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

common=$(git_here rev-parse --path-format=absolute --git-common-dir 2>/dev/null) ||
  publish checkout-missing 'could not identify the launch repository'
observed_repository=$(stat -Lc '%d:%i' "$common" 2>/dev/null) ||
  publish checkout-missing 'could not identify the launch repository'
ref=refs/remotes/origin/main
if git_here symbolic-ref --quiet "$ref" >/dev/null 2>&1; then
  publish symbolic-destination 'origin/main is a symbolic reference'
fi
old=$(git_here show-ref --verify --hash "$ref" 2>/dev/null) || old=''
export GIT_TERMINAL_PROMPT=0
advertised=$(timeout 20s git -C "$checkout" ls-remote --exit-code "$canonical_url" refs/heads/main 2>/dev/null) ||
  publish fetch-failed 'could not read the advertised canonical main'
IFS=$'\t' read -r tip advertised_ref <<<"$advertised"
[[ "$advertised_ref" == refs/heads/main && "$tip" =~ ^([a-f0-9]{40}|[a-f0-9]{64})$ ]] ||
  publish fetch-failed 'canonical origin returned an invalid main reference'

# Fetch objects without a destination. Fetch itself must never resolve a
# symbolic tracking ref and update its referent (which could be local main).
timeout 60s git -C "$checkout" fetch --quiet --no-tags --no-prune --refmap='' \
  --no-recurse-submodules --no-write-fetch-head --no-auto-maintenance --no-write-commit-graph \
  "$canonical_url" "$tip" 2>/dev/null || publish fetch-failed 'fetch of canonical main failed'
if git_here symbolic-ref --quiet "$ref" >/dev/null 2>&1; then
  publish symbolic-destination 'origin/main is a symbolic reference'
fi
git_here update-ref --no-deref "$ref" "$tip" "$old" 2>/dev/null ||
  publish tracking-changed 'origin/main changed while fetching'
head=$(git_here rev-parse --verify HEAD 2>/dev/null) ||
  publish rules-unreadable 'could not read HEAD'
count=$(git_here rev-list --count "$head..$tip" 2>/dev/null) ||
  publish rules-unreadable 'could not count commits behind origin/main'
upstream_rules=$(git_here rev-parse --verify "$tip:AGENTS.md" 2>/dev/null) ||
  publish rules-unreadable 'could not read upstream AGENTS.md'
local_rules=$(git_here rev-parse --verify "$head:AGENTS.md" 2>/dev/null) || local_rules=''
revision=$tip
repository=$observed_repository
behind=$count
rules_differ=false
[[ "$local_rules" == "$upstream_rules" ]] || rules_differ=true
publish
printf 'myParcelle start folder: %s commits behind main; AGENTS.md differs: %s\n' "$behind" "$rules_differ"
