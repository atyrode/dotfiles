#!@bash@
# shellcheck shell=bash
# gh for omp's agent processes. Every call, whatever the repository (they all
# spend the one token's hourly quota), goes through myParcelle's quota-guarded
# launcher (scripts/ci/bin/gh, kept at main by the atyrode-gh-guard-sync
# timer): it keeps the floor the WSL autoscaler, merges and releases rely on
# and refuses an agent session's bulk reads past its hourly cap. Without the
# guard (no guard copy, no bun) a call is refused, never run unguarded; only
# git's credential helper always reaches the real gh (git costs no API quota).
set -u
# Tokens pass through this script: never trace it, whatever the caller set.
set +x

# The real gh is pinned, never looked up on PATH: there it could be the user's
# routed gh (which sends agents back here, so one call would be admitted twice),
# another omp build's shim, or a checkout's launcher.
real=@gh@

# The quota policy holds where Home Manager installs the guard's sync timer
# (dev-01): elsewhere there is no guard to go through, and gh is the real one.
if [[ ! -e ${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/atyrode-gh-guard-sync.timer ]]; then
  exec "$real" "$@"
fi

# The agents' GitHub App (modules/nixos/github-agent-broker.nix): the accounts
# it is installed on are listed in @enrolled@, and its broker has a socket for
# each. A call for such an account carries one of the App's installation tokens
# (its own hourly quota, an hour long, only the installation's repositories);
# if the broker cannot give one, the call is refused, never sent with the
# operator's login. A call for any other account keeps the operator's login.
brokers=@brokers@
enrolled=@enrolled@

refuse() {
  printf 'gh: refused: %s\n' "$1" >&2
  exit 75
}
is_enrolled() {
  [[ -n $1 && -r $enrolled ]] && @grep@ -qxF -- "$1" "$enrolled"
}
# The account of a repository as gh takes it (OWNER/REPO, HOST/OWNER/REPO or a
# URL); nothing for a host other than github.com.
repo_owner() {
  local repo=${1#https://}
  repo=${repo#http://}
  repo=${repo#git@}
  repo=${repo/://}
  if [[ $repo == */*/* ]]; then
    [[ ${repo%%/*} == github.com ]] || return 0
    repo=${repo#*/}
  fi
  [[ $repo == */* ]] && printf '%s' "${repo%%/*}"
}
# Sets `owner` to the account a call is for, as gh resolves its destination:
# a `gh api` path naming one, then --repo, then GH_REPO, then the github.com
# remotes of the checkout. Another host leaves it empty; remotes of several
# accounts, one of them enrolled, are ambiguous and refused.
call_owner() {
  owner=''
  local arg command='' endpoint='' hostname=${GH_HOST:-github.com} repo=${GH_REPO:-} expect=''
  for arg in "$@"; do
    if [[ -n $expect ]]; then
      case $expect in repo) repo=$arg ;; hostname) hostname=$arg ;; esac
      expect=''
      continue
    fi
    case $arg in
      -R | --repo) expect=repo ;;
      --repo=*) repo=${arg#--repo=} ;;
      -R?*) repo=${arg#-R} ;;
      --hostname) [[ $command == api ]] && expect=hostname || expect=skip ;;
      --hostname=*) hostname=${arg#--hostname=} ;;
      # gh api's other options with a value: the value is no endpoint.
      --cache | --field | --header | --input | --jq | --method | --preview | --raw-field | --template | -[FHqXpft])
        [[ $command == api ]] && expect=skip
        ;;
      -*) ;;
      *)
        if [[ -z $command ]]; then
          command=$arg
        elif [[ $command == api && -z $endpoint ]]; then
          endpoint=${arg#/}
        fi
        ;;
    esac
  done
  [[ $hostname == github.com ]] || return 0
  case $endpoint in
    repos/*/* | orgs/*/* | orgs/*)
      endpoint=${endpoint#*/}
      owner=${endpoint%%/*}
      return 0
      ;;
  esac
  if [[ -n $repo ]]; then
    owner=$(repo_owner "$repo")
    return 0
  fi
  local url owners=()
  while read -r _ url _; do
    url=$(repo_owner "$url")
    [[ -n $url && " ${owners[*]} " != *" $url "* ]] && owners+=("$url")
  done < <(@git@ remote -v 2>/dev/null)
  if ((${#owners[@]} > 1)); then
    for url in "${owners[@]}"; do
      is_enrolled "$url" && refuse "this checkout has GitHub remotes of several accounts (${owners[*]}); name the repository with --repo."
    done
    return 0
  fi
  owner=${owners[0]:-}
}
# For an enrolled account, sets `token` to the broker's token and succeeds;
# fails for any other account. An enrolled account whose broker does not answer
# (no socket, stopped, an error) ends the call.
broker_token() {
  is_enrolled "$1" || return 1
  local socket=$brokers/$1.sock
  # --disable first: the user's curlrc must not trace or redirect the response.
  if [[ -S $socket ]] && token=$(@curl@ --disable --silent --fail --max-time 30 --unix-socket "$socket" http://broker/token) && [[ -n $token ]]; then
    return 0
  fi
  refuse "the agents' GitHub App broker did not answer for $1 (systemctl status github-agent-broker); the operator's login is never used instead."
}

if [[ ${1:-} == auth ]]; then
  # A token in an agent's hands is a way around the floor (curl, a script's own client).
  for arg in "$@"; do
    if [[ $arg == token || $arg == -t || $arg == --show-token || $arg == --show-token=* ]]; then
      printf '%s\n' 'gh: refused: agents never read the GitHub token; call GitHub through gh, which keeps the shared quota floor.' >&2
      exit 1
    fi
  done
  exec "$real" "$@"
fi

call_owner "$@"
if broker_token "$owner"; then
  export GH_TOKEN=$token MYPARCELLE_GH_CREDENTIAL=app:$owner
fi

# One revision for the whole call: resolve the symlink the sync swaps once.
root=$(@readlink@ -f "${XDG_DATA_HOME:-$HOME/.local/share}/atyrode/gh-guard/current" 2>/dev/null) || root=
guard=$root/scripts/ci/bin/gh
if [[ -z $root || ! -x $guard || ! -x @bunbin@/bun ]]; then
  printf '%s\n' 'gh: refused: the quota guard is not installed, and agents never call GitHub without it (systemctl --user start atyrode-gh-guard-sync).' >&2
  exit 75
fi

# Outside `nix develop` bun is not on PATH: the launcher gets the pinned one
# (the real gh inherits that PATH and MYPARCELLE_REAL_GH, as under nix develop).
export MYPARCELLE_REAL_GH=$real
export PATH=@bunbin@:$PATH
exec "$guard" "$@"
