# shellcheck shell=bash
# The user service supplies the operator checkout and XDG state directory.
set -euo pipefail
umask 077
checkout=$1
state=$2
mkdir -p -- "${state%/*}"
git_here() { git -C "$checkout" "$@"; }

checked=$(date -u +%Y-%m-%dT%H:%M:%SZ)
behind=null
revision=
publish() {
  local reason=$1 since='' message='' previous temporary
  if [[ -n "$reason" ]]; then
    since=$checked
    if [[ -f "$state" ]] && previous=$(jq -er --arg reason "$reason" --argjson behind "$behind" '
      select(.reason == $reason or (.behind > 0 and $behind > 0)) | .since | strings
    ' "$state" 2>/dev/null); then
      since=$previous
    fi
    if [[ "$behind" == null ]]; then
      message="myParcelle start folder freshness is unknown since $since: $reason"
    else
      message="myParcelle start folder is $behind commits behind main since $since: $reason"
    fi
  fi
  temporary=$(mktemp "${state}.XXXXXX")
  trap 'rm -f -- "${temporary:-}"' EXIT
  jq -n --arg checked "$checked" --arg since "$since" --arg revision "$revision" \
    --argjson behind "$behind" --arg reason "$reason" --arg message "$message" '
      def optional: if . == "" then null else . end;
      {checked:$checked, since:($since|optional), revision:($revision|optional),
       behind:$behind, reason:($reason|optional), message:($message|optional)}
    ' >"$temporary"
  mv -fT -- "$temporary" "$state"
  trap - EXIT
  if [[ -n "$message" ]]; then
    printf '%s\n' "$message" >&2
    exit 1
  fi
}

root=$(git_here rev-parse --show-toplevel 2>/dev/null) || publish 'not a Git checkout'
[[ "$root" == "$checkout" ]] || publish 'not the configured checkout root'
# Fetch updates the tracking ref, not HEAD, the index or the working files.
# Leave the operator's FETCH_HEAD alone and do not prompt out of a user timer.
GIT_TERMINAL_PROMPT=0 timeout 60s git -C "$checkout" fetch --quiet --no-tags \
  --no-recurse-submodules --no-write-fetch-head origin \
  '+refs/heads/main:refs/remotes/origin/main' 2>/dev/null || publish 'fetch of origin/main failed'
revision=$(git_here rev-parse --verify 'refs/remotes/origin/main^{commit}') || publish 'origin/main is not a commit'
head=$(git_here rev-parse --verify HEAD 2>/dev/null) || publish 'cannot read HEAD'
behind=$(git_here rev-list --count "$head..$revision" 2>/dev/null) || {
  behind=null
  publish 'cannot count commits from HEAD'
}
branch=$(git_here symbolic-ref --quiet HEAD) || publish 'HEAD is detached'
[[ "$branch" == refs/heads/main ]] || publish 'HEAD is not on main'
changes=$(GIT_OPTIONAL_LOCKS=0 git_here status --porcelain=v1 --untracked-files=no --ignore-submodules=none) ||
  publish 'cannot read tracked-file status'
[[ -z "$changes" ]] || publish 'tracked files have local changes'
if ! git_here merge-base --is-ancestor "$head" "$revision"; then
  if [[ "$behind" == 0 ]]; then publish 'local main is ahead of origin/main'; fi
  publish 'local main and origin/main have diverged'
fi
if [[ "$behind" != 0 ]]; then
  # The operator may have switched branches or advanced main during the checks.
  # Confirm the branch and commit together just before handing off to Git.
  [[ $(git_here for-each-ref --format='%(HEAD) %(objectname)' refs/heads/main) == "* $head" ]] ||
    publish 'HEAD changed while checking the checkout'
  git_here merge --quiet --ff-only --no-autostash --no-overwrite-ignore "$revision" 2>/dev/null ||
    publish 'Git refused the fast-forward (local changes or a file in the way)'
  behind=0
fi
publish ''
