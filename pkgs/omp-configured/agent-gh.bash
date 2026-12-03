#!@bash@
# shellcheck shell=bash
# gh for omp's agent shells. A call about tyrode-dev/myParcelle goes through
# that repository's quota-guarded launcher (scripts/ci/bin/gh, kept at main by
# the atyrode-gh-guard-sync timer) so the whole fleet shares one hourly budget
# on the one GitHub token; any other repository, and any call the guard cannot
# serve (no guard copy, no bun), runs the real gh unchanged. The launcher's own
# guard falls back to the real gh when it breaks before it has sent anything.
set -u

# The real gh: the first one on PATH that is neither this shim nor another
# generation of it (an omp started from another build puts its own shim in
# front of this one, and two shims would otherwise pick each other forever).
real=
while IFS= read -r candidate; do
  if [[ -x $candidate && ! $candidate -ef $0 && $candidate != */libexec/omp-configured/agent-path/gh && $candidate != */scripts/ci/bin/gh ]]; then
    real=$candidate
    break
  fi
done < <(type -aP gh)
if [[ -z $real ]]; then
  printf '%s\n' 'gh: no gh on PATH besides the agent launcher.' >&2
  exit 127
fi

# One revision for the whole call: resolve the symlink the sync swaps once.
root=$(@readlink@ -f "${XDG_DATA_HOME:-$HOME/.local/share}/atyrode/gh-guard/current" 2>/dev/null) || root=
guard=$root/scripts/ci/bin/gh
if [[ ${1:-} == auth || -z $root || ! -x $guard || ! -x @bunbin@/bun ]]; then
  exec "$real" "$@"
fi

# Which repository the call is about: -R/--repo (last one wins), else the
# repository of an API path, else GH_REPO, else one named among the leading
# words, else the working directory's origin.
target=tyrode-dev/myparcelle
normal() {
  local value=${1,,}
  value=${value#https://}
  value=${value#http://}
  value=${value#github.com/}
  value=${value%.git}
  printf '%s' "${value%/}"
}
named=
api=
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case ${args[i]} in
    -R | --repo) named=$(normal "${args[i + 1]:-}") ;;
    --repo=*) named=$(normal "${args[i]#--repo=}") ;;
    -R?*) named=$(normal "${args[i]#-R}") ;;
  esac
done
if [[ ${args[0]:-} == api || ${args[1]:-} == api ]]; then
  for arg in "${args[@]}"; do
    lower=${arg,,}
    [[ $lower == repos/$target || $lower == repos/$target/* || $lower == /repos/$target || $lower == /repos/$target/* ]] && api=$target
  done
fi
repo=${named:-}
[[ -z $repo ]] && repo=$api
[[ -z $repo && -n ${GH_REPO:-} ]] && repo=$(normal "$GH_REPO")
if [[ -z $repo ]]; then
  # A repository or URL given as one of the leading words (`gh repo view o/r`, `gh pr view <url>`).
  for ((i = 0; i < ${#args[@]} && i < 4; i++)); do
    [[ ${args[i]} == -* ]] && break
    lower=${args[i],,}
    if [[ $lower == "$target" || $lower == https://github.com/$target || $lower == https://github.com/$target/* || $lower == https://api.github.com/repos/$target || $lower == https://api.github.com/repos/$target/* ]]; then
      repo=$target
    fi
  done
fi
if [[ -z $repo ]]; then
  # No repository named: gh uses the working directory's.
  remote=$(@git@ remote get-url origin 2>/dev/null) || remote=
  remote=${remote,,}
  [[ $remote =~ [:/]tyrode-dev/myparcelle(\.git)?/?$ ]] && repo=$target
fi
if [[ $repo != "$target" ]]; then
  exec "$real" "$@"
fi

# Outside `nix develop` bun is not on PATH: the launcher gets the pinned one
# (the real gh inherits that PATH and MYPARCELLE_REAL_GH, as under nix develop).
export MYPARCELLE_REAL_GH=$real
export PATH=@bunbin@:$PATH
exec "$guard" "$@"
