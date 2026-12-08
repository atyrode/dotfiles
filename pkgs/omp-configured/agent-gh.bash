#!@bash@
# shellcheck shell=bash
# gh for omp's agent processes. Every call, whatever the repository (they all
# spend the one token's hourly quota), goes through myParcelle's quota-guarded
# launcher (scripts/ci/bin/gh, kept at main by the atyrode-gh-guard-sync
# timer): it keeps the floor the WSL autoscaler, merges and releases rely on
# and refuses an agent session's bulk reads past its hourly cap. Without the
# guard (no guard copy, no bun) a call is refused, never run unguarded; only
# git's credential helper always reaches the real gh.
set -u

# The real gh: the one handed over by the routed gh (modules/home/agent-tools),
# else the first one on PATH that is neither this shim nor another generation
# of it (an omp started from another build puts its own shim in front of this
# one, and two shims would otherwise pick each other forever).
real=
if [[ ${MYPARCELLE_REAL_GH:-} == /* && -x ${MYPARCELLE_REAL_GH:-} && ! ${MYPARCELLE_REAL_GH:-} -ef $0 ]]; then
  real=$MYPARCELLE_REAL_GH
else
  while IFS= read -r candidate; do
    if [[ -x $candidate && ! $candidate -ef $0 && $candidate != */libexec/omp-configured/agent-path/gh && $candidate != */scripts/ci/bin/gh ]]; then
      real=$candidate
      break
    fi
  done < <(type -aP gh)
fi
if [[ -z $real ]]; then
  printf '%s\n' 'gh: no gh on PATH besides the agent launcher.' >&2
  exit 127
fi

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
