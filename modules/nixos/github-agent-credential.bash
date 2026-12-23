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
for arg in "$@"; do
  if [[ -n $expect ]]; then
    case $expect in repo) repo=$arg ;; hostname) hostname=$arg ;; esac
    expect=''
    continue
  fi
  # `gh repo` options whose value could be taken for the repository (`--source`
  # is a flag of `repo list` alone).
  if [[ $command == repo ]]; then
    case $arg in
      -u | --upstream-remote-name | -d | --description | -g | --gitignore | --homepage | --fork-name | --remote-name | --branch) expect=skip && continue ;;
      -s | --source) [[ $subcommand != list ]] && expect=skip && continue ;;
    esac
  fi
  case $arg in
    -R | --repo) expect=repo ;;
    --repo=*) repo=${arg#--repo=} ;;
    -R?*) repo=${arg#-R} ;;
    --hostname) expect=hostname ;;
    --hostname=*) hostname=${arg#--hostname=} ;;
    # gh api's other options with a value: the value is no endpoint.
    --cache | --field | --header | --input | --jq | --method | --preview | --raw-field | --template | -[FHqXpft])
      if [[ $command == api ]]; then
        expect=skip
      elif [[ $arg == @(--jq|--template|-[FHqpt]) ]]; then
        expect=skip # pr/issue: --body-file, --head, --jq, --project, --title
      fi
      ;;
    # pr/issue options with a value: the value is no selector.
    --body | --body-file | --title | --base | --head | --label | --add-label | --remove-label | --assignee | --add-assignee | --remove-assignee | --milestone | --reviewer | --add-reviewer | --remove-reviewer | --project | --add-project | --remove-project | --json | --subject | --match-head-commit | --author-email | --reason | --comment | --parent | --duplicate-of | --blocked-by | --blocking | --add-sub-issue | --remove-sub-issue | --add-blocked-by | --remove-blocked-by | --add-blocking | --remove-blocking | -[bBlamrcT])
      [[ $command != api ]] && expect=skip
      ;;
    -*) ;;
    *)
      if [[ -z $command ]]; then
        command=$arg
      elif [[ $command == api && -z $endpoint ]]; then
        endpoint=${arg#/}
      elif [[ ($command == pr || $command == issue || $command == repo) && -z $subcommand ]]; then
        subcommand=$arg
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
    if [[ $subcommand != @(list|ls|create|new|status) && ${selector,,} =~ ^https://github\.com/([^/]+/[^/]+)/(pull|issues)/[0-9]+([/?#]|$) ]]; then
      repo=${BASH_REMATCH[1]}
    fi
    ;;
  repo)
    case $subcommand in
      # The owner itself, when `repo list` names one.
      list | ls) [[ -n $selector ]] && owner=$selector ;;
      # `rename` takes a new name; a bare name (`repo create x`) names no account.
      rename) ;;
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
