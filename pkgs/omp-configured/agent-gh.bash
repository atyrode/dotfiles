#!@bash@
# shellcheck shell=bash
# gh for omp's agent processes. Every call, whatever the repository (they all
# spend the one token's hourly quota), goes through myParcelle's quota-guarded
# launcher (scripts/ci/bin/gh, kept at main by the atyrode-gh-guard-sync
# timer): it keeps the floor the WSL autoscaler, merges and releases rely on
# and refuses an agent session's bulk reads past its hourly cap. Without the
# guard (no guard copy, no bun) a call is refused, never run unguarded; git's
# credential helper never goes through the guard.
set -u

# The real gh is pinned, never looked up on PATH: there it could be the user's
# routed gh (which sends agents back here, so one call would be admitted twice),
# another omp build's shim, or a checkout's launcher.
real=@gh@

# The quota policy holds where Home Manager installs the guard's sync timer
# (dev-01): elsewhere there is no guard to go through, and gh is the real one.
if [[ ! -e ${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/atyrode-gh-guard-sync.timer ]]; then
  exec "$real" "$@"
fi

# The agents' GitHub App (modules/nixos/github-agent-broker.nix): its broker
# has a socket for each account the App is installed on. A call for such an
# account carries one of the App's installation tokens (its own hourly quota,
# an hour long, only the installation's repositories); any other call keeps the
# operator's login.
brokers=@brokers@

# The account a call is for, as gh would pick the repository: --repo, then
# GH_REPO, then the checkout's origin; a `gh api` path naming one wins.
remote_owner() {
  local url
  url=$(@git@ remote get-url origin 2>/dev/null) || return 0
  [[ $url =~ github\.com[:/]([^/]+)/ ]] && printf '%s' "${BASH_REMATCH[1]}"
}
call_owner() {
  local arg previous='' repo=${GH_REPO:-} path=''
  for arg in "$@"; do
    case $previous in -R | --repo) repo=$arg ;; esac
    case $arg in
      --repo=*) repo=${arg#--repo=} ;;
      -R?*) repo=${arg#-R} ;;
      repos/*/* | /repos/*/* | orgs/* | /orgs/*) [[ -z $path ]] && path=${arg#/} ;;
    esac
    previous=$arg
  done
  if [[ -n $path ]]; then
    path=${path#*/}
    printf '%s' "${path%%/*}"
  elif [[ -n $repo ]]; then
    repo=${repo#https://}
    repo=${repo#github.com/}
    printf '%s' "${repo%%/*}"
  else
    remote_owner
  fi
}
# Sets `token` to the broker's token of that kind for that account and
# succeeds; fails where the account has no socket. A socket whose broker does
# not answer ends the call: never the operator's login instead.
broker_token() {
  local socket=$brokers/$1.sock
  [[ -n $1 && -S $socket ]] || return 1
  token=$(@curl@ --silent --fail --max-time 30 --unix-socket "$socket" "http://broker/$2") && [[ -n $token ]] && return 0
  printf 'gh: refused: the agents GitHub App broker did not answer for %s (systemctl status github-agent-broker); not falling back to the operator login.\n' "$1" >&2
  exit 75
}

if [[ ${1:-} == auth ]]; then
  # A token in an agent's hands is a way around the floor (curl, a script's own client).
  for arg in "$@"; do
    if [[ $arg == token || $arg == -t || $arg == --show-token || $arg == --show-token=* ]]; then
      printf '%s\n' 'gh: refused: agents never read the GitHub token; call GitHub through gh, which keeps the shared quota floor.' >&2
      exit 1
    fi
  done
  # git asks for github.com credentials: the App's push token for an account
  # it is installed on (contents and workflows only), else the operator's.
  if [[ ${2:-} == git-credential && ${3:-} == get ]]; then
    request=$(cat)
    host='' path=''
    while IFS='=' read -r key value; do
      case $key in host) host=$value ;; path) path=$value ;; esac
    done <<<"$request"
    if [[ $host == github.com ]]; then
      owner=${path%%/*}
      [[ -n $owner ]] || owner=$(remote_owner)
      if broker_token "$owner" git-token; then
        printf 'protocol=https\nhost=github.com\nusername=x-access-token\npassword=%s\n' "$token"
        exit 0
      fi
    fi
    exec "$real" "$@" <<<"$request"
  fi
  exec "$real" "$@"
fi

if broker_token "$(call_owner "$@")" token; then
  export GH_TOKEN=$token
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
