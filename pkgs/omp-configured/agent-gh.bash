#!@bash@
# shellcheck shell=bash
# gh for omp's agent shells. A call about tyrode-dev/myParcelle goes through
# that repository's quota-guarded launcher (scripts/ci/bin/gh, kept at main by
# the atyrode-gh-guard-sync timer) so the whole fleet shares one hourly budget
# on the one GitHub token; any other repository, and any call the guard cannot
# serve, runs the real gh unchanged. Nothing here ever fails a call the real gh
# could have served.
set -u

real=
while IFS= read -r candidate; do
  if [[ -x $candidate && ! $candidate -ef $0 && $candidate != */scripts/ci/bin/gh ]]; then
    real=$candidate
    break
  fi
done < <(type -aP gh)
if [[ -z $real ]]; then
  printf '%s\n' 'gh: no gh on PATH besides the agent launcher.' >&2
  exit 127
fi

guard=${OMP_GH_GUARD_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/atyrode/gh-guard/current}/scripts/ci/bin/gh
if [[ ${1:-} == auth || ! -x $guard || ! -x @bunbin@/bun ]]; then
  exec "$real" "$@"
fi

target=tyrode-dev/myParcelle
guarded=false
explicit=false
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case ${args[i]} in
    -R | --repo)
      explicit=true
      [[ ${args[i + 1]:-} == "$target" ]] && guarded=true
      ;;
    -R"$target" | --repo="$target") explicit=true guarded=true ;;
    -R* | --repo=*) explicit=true ;;
    *"$target"*) [[ $explicit == false ]] && guarded=true ;;
  esac
done
if [[ $explicit == false && -n ${GH_REPO:-} ]]; then
  explicit=true
  [[ $GH_REPO == "$target" ]] && guarded=true
fi
if [[ $explicit == false && $guarded == false ]]; then
  # No repository named: gh uses the working directory's.
  remote=$(@git@ remote get-url origin 2>/dev/null) || remote=
  [[ ${remote,,} == *"${target,,}"* ]] && guarded=true
fi
if [[ $guarded == false ]]; then
  exec "$real" "$@"
fi

# Outside `nix develop` bun is not on PATH: the launcher gets the pinned one.
export MYPARCELLE_REAL_GH=$real
export PATH=@bunbin@:$PATH
exec "$guard" "$@"
