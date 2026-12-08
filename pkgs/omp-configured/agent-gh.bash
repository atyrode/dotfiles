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

# The real gh is pinned, never looked up on PATH: there it could be the user's
# routed gh (which sends agents back here, so one call would be admitted twice),
# another omp build's shim, or a checkout's launcher.
real=@gh@

# The quota policy holds where Home Manager installs the guard's sync timer
# (dev-01): elsewhere there is no guard to go through, and gh is the real one.
if [[ ! -e ${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/atyrode-gh-guard-sync.timer ]]; then
  exec "$real" "$@"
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
