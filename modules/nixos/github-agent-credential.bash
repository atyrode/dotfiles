#!@bash@
# shellcheck shell=bash
# Which GitHub credential an agent's gh call uses, for myParcelle's quota guard
# launcher (scripts/ci/bin/gh), which runs it as /etc/github-agent-broker/credential
# with the call's arguments, in the call's directory, before admitting it.
#
# The agents' GitHub App is installed on the accounts listed in @enrolled@ and
# its broker (./github-agent-broker.nix) has a socket for each, through which it
# sends agents' requests to GitHub with the installation's token: no token ever
# reaches an agent. For a call whose destination is such an account this
# prints, one per line, what the launcher exports for the call:
#   GH_CONFIG_DIR=<gh configuration naming that account's socket (http_unix_socket)>
#   GH_TOKEN=github-agent-broker   (a placeholder the broker replaces)
#   MYPARCELLE_GH_CREDENTIAL=app:<account>   (the quota pool the guard admits it against)
#   MYPARCELLE_GH_BROKER=proxy-v1   (the broker keeps that pool's floors; the guard may leave them to it)
# and exits 0. A call for no enrolled account (another account's repository, or
# none) goes to the first enrolled account's socket, where the broker reads
# public repositories and refuses writes. A broker that does not answer, a host
# other than github.com, or an account that cannot be told apart from an
# enrolled one exits 75 with a reason on stderr. There is no answer that leaves
# the call to the operator's login.
set -u
brokers=@brokers@
configs=@configs@
enrolled=@enrolled@

refuse() {
  printf 'gh: refused: %s\n' "$1" >&2
  exit 75
}
lower() {
  printf '%s' "${1,,}"
}
# GitHub account names are case-insensitive: compared in lower case.
is_enrolled() {
  [[ -n $1 && -r $enrolled ]] && @grep@ -qixF -- "$1" "$enrolled"
}
# The account of a repository as gh takes it (OWNER/REPO, HOST/OWNER/REPO or a
# URL, scp-style `user@host:OWNER/REPO` included); nothing for a host other
# than github.com. A URL or scp form always names its host: `user@host:app.git`
# (a Clever Cloud remote, say) is another host, never OWNER/REPO.
# $2 = remote: a git remote, where a bare OWNER/REPO is a filesystem path and
# file:// is local whatever its authority.
repo_owner() {
  local repo=$1 host='' path bare=''
  [[ ${2:-} == remote && (${repo,,} == file://* || $repo != *:*) ]] && return 0
  if [[ $repo == *://* ]]; then
    # scheme://[user@]host[:port]/path: the authority ends at the first slash.
    repo=${repo#*://}
    host=${repo%%/*}
    path=${repo#"$host"}
    host=${host##*@}
    host=${host%%:*}
  elif [[ $repo =~ ^[^/]+: ]]; then
    # scp: [user@]host:path, a colon before any slash.
    host=${repo%%:*}
    host=${host##*@}
    path=${repo#*:}
  else
    # OWNER/REPO, or HOST/OWNER/REPO; a local path (absolute or relative) is no repository on GitHub.
    [[ $repo == /* || $repo == .* ]] && return 0
    path=$repo
    bare=1
    if [[ $path == */*/* ]]; then
      host=${path%%/*}
      path=${path#*/}
    fi
  fi
  path=${path#/}
  # Only the bare form may name no host; an empty URL authority (file:///...) is local.
  if [[ -z $host ]]; then
    [[ -n $bare ]] || return 0
  elif [[ $(lower "$host") != github.com ]]; then
    return 0
  fi
  [[ $path == */* ]] && lower "${path%%/*}"
}

# The account a call is for, as gh resolves its destination: a `gh api` path
# naming one; a pull request or issue URL as the selector of a `pr` or `issue`
# command, or the repository a `repo` command takes (both over --repo, as in
# gh); then --repo, then GH_REPO, then the github.com remotes of the checkout (a
# path's `{owner}` or `:owner` placeholder is filled from the same repository
# context). Another host has none; remotes of several accounts, one of them
# enrolled, are ambiguous and refused.
owner=''
command='' subcommand='' endpoint='' selector='' seen='' hostname=${GH_HOST:-github.com} repo=${GH_REPO:-} expect=''
# The options of the command at hand that take a value, as gh declares them, so
# that no value is taken for an endpoint or a selector and no flag without one
# swallows the argument after it: long names between spaces, then short letters.
long=' ' short=R
for arg in "$@"; do
  if [[ -n $expect ]]; then
    case $expect in repo) repo=$arg ;; hostname) hostname=$arg ;; esac
    expect=''
    continue
  fi
  case $arg in
    --repo) expect=repo ;;
    --repo=*) repo=${arg#--repo=} ;;
    --hostname) expect=hostname ;;
    --hostname=*) hostname=${arg#--hostname=} ;;
    --*) [[ $long == *" ${arg#--} "* ]] && expect=skip ;;
    -?*)
      # A command with no option list may get a text that starts with a dash (`release create --notes "- ..."`):
      # only `-R` itself is read there.
      [[ $command == @(api|pr|issue|repo) || $arg == -R* ]] || continue
      # pflag's clusters: the first letter that takes a value ends one (`-sd`, `-cbtext`, `-Rowner/repo`).
      cluster=${arg#-}
      while [[ -n $cluster ]]; do
        flag=${cluster:0:1}
        cluster=${cluster:1}
        [[ $short == *"$flag"* ]] || continue
        if [[ -z $cluster ]]; then
          expect=skip
          [[ $flag == R ]] && expect=repo
        elif [[ $flag == R ]]; then
          repo=${cluster#=}
        fi
        break
      done
      ;;
    *)
      if [[ -z $command ]]; then
        command=$arg
        [[ $command == api ]] && long=' cache field header input jq method preview raw-field template ' short=FHqXpftR
      elif [[ $command == api && -z $endpoint ]]; then
        endpoint=${arg#/}
      elif [[ ($command == pr || $command == issue || $command == repo) && -z $subcommand ]]; then
        case $arg in ls) subcommand=list ;; new) subcommand=create ;; co) subcommand=checkout ;; *) subcommand=$arg ;; esac
        long=' add-assignee add-blocked-by add-blocking add-label add-project add-reviewer add-sub-issue add-topic app assignee attach author author-email base blocked-by blocking body body-file branch branch-repo color comment default-branch description duplicate-of exclude fork-name gitignore head homepage interval jq json label language license limit match-head-commit mention milestone name org output parent project reason recover ref remote remote-name remove-assignee remove-blocked-by remove-blocking remove-label remove-project remove-reviewer remove-sub-issue remove-topic reviewer search source squash-merge-commit-message state subject team template title topic type upstream-remote-name visibility worktree '
        # Four names are a plain flag on one command and take a value on others.
        case "$command $subcommand" in
          'pr review') long=${long/ comment / } ;;
          'repo list') long=${long/ source / } ;;
          'repo fork') long=${long/ remote / } ;;
          'repo edit') long=${long/ template / } ;;
        esac
        case "$command $subcommand" in
          'pr view' | 'issue view' | 'issue status' | 'pr status') short=qtR ;;
          'pr checks') short=iqtR ;;
          'pr checkout') short=bR ;;
          'pr close' | 'pr reopen' | 'issue reopen') short=cR ;;
          'pr comment' | 'pr review' | 'issue comment') short=bFR ;;
          'pr diff') short=eR ;;
          'pr edit') short=BbFmtR ;;
          'pr lock' | 'issue lock') short=rR ;;
          'pr merge') short=AbFtR ;;
          'pr revert') short=bFtR ;;
          'pr list') short=aABHqlLSstR ;;
          'pr create') short=aBbFHlmprTtR ;;
          'issue close') short=crR ;;
          'issue develop') short=bnR ;;
          'issue edit') short=bFmtR ;;
          'issue list') short=aAqlLmSstR ;;
          'issue create') short=abFlmpTtR ;;
          'repo view') short=bqt ;;
          'repo clone') short=u ;;
          'repo create') short=dghlprst ;;
          'repo edit') short=dh ;;
          'repo sync') short=bs ;;
          'repo list') short=qlLt ;;
          'repo read-dir') short=qtR ;;
          'repo read-file') short=oqtR ;;
        esac
      elif [[ -n $subcommand && -z $seen ]]; then
        seen=1
        selector=$arg
      fi
      ;;
  esac
done
[[ $(lower "$hostname") == github.com ]] ||
  refuse "the agents' GitHub App is on github.com alone, and agents never use the operator's login on $hostname."
case $command in
  pr | issue)
    # A `list` or `create` takes no selector; a number or a branch names no account.
    if [[ $subcommand != @(list|create|status) && ${selector,,} =~ ^https://github\.com/([^/]+/[^/]+)/(pull|issues)/[0-9]+([/?#]|$) ]]; then
      repo=${BASH_REMATCH[1]}
    fi
    ;;
  repo)
    case $subcommand in
      # The owner itself, when `repo list` names one.
      list) [[ -n $selector ]] && owner=$selector ;;
      # `rename` takes a new name, `read-file` and `read-dir` a path in the repository; a bare name (`repo create x`)
      # names no account.
      rename | read-file | read-dir) ;;
      *) [[ $selector == */* ]] && repo=$selector ;;
    esac
    ;;
esac
endpoint=${endpoint#https://api.github.com/}
case $(lower "$endpoint") in
  repos/*/* | orgs/*/* | orgs/*)
    endpoint=${endpoint#*/}
    owner=${endpoint%%/*}
    ;;
esac
# gh fills `{owner}` and the older `:owner` from the repository context.
if [[ -z $owner || $owner == '{owner}' || $owner == ':owner' ]]; then
  owner=''
  if [[ -n $repo ]]; then
    owner=$(repo_owner "$repo")
  else
    owners=()
    while read -r _ url _; do
      url=$(repo_owner "$url" remote)
      [[ -n $url && " ${owners[*]} " != *" $url "* ]] && owners+=("$url")
    done < <(@git@ remote -v 2>/dev/null)
    if ((${#owners[@]} > 1)); then
      for url in "${owners[@]}"; do
        is_enrolled "$url" && refuse "this checkout has GitHub remotes of several accounts (${owners[*]}); name the repository with --repo."
      done
      owners=()
    fi
    owner=${owners[0]:-}
  fi
fi
owner=$(lower "$owner")
if ! is_enrolled "$owner"; then
  other=$owner
  owner=
  [[ -r $enrolled ]] && read -r owner <"$enrolled"
  [[ -n $owner ]] || refuse "no account of the agents' GitHub App is listed, and agents never use the operator's login."
  if [[ -n $other ]]; then
    printf "gh: the agents' GitHub App is not installed on %s: only public reads work there, and the operator's login is never used.\n" "$other" >&2
  else
    printf "gh: this call names no account: using the agents' GitHub App on %s (name a repository with --repo to use another).\n" "$owner" >&2
  fi
fi

socket=$brokers/$owner.sock
# The broker answers /health itself, nothing goes to GitHub; --disable first: the user's curlrc must not redirect it.
if [[ -S $socket && -r $configs/$owner/config.yml ]] && @curl@ --disable --silent --fail --max-time 30 --output /dev/null --unix-socket "$socket" http://github-agent-broker/health; then
  printf 'GH_CONFIG_DIR=%s\nGH_TOKEN=github-agent-broker\nMYPARCELLE_GH_CREDENTIAL=app:%s\nMYPARCELLE_GH_BROKER=proxy-v1\n' "$configs/$owner" "$owner"
  exit 0
fi
refuse "the agents' GitHub App broker did not answer for $owner (systemctl status github-agent-broker); the operator's login is never used instead."
