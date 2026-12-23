#!@bash@
# shellcheck shell=bash
# gh for omp's agent processes: whatever arrives here is an agent's call. Every
# call, whatever the repository, goes through myParcelle's quota-guarded
# launcher (scripts/ci/bin/gh, kept at main by the atyrode-gh-guard-sync
# timer): it keeps the floor the WSL autoscaler, merges and releases rely on
# and refuses an agent session's bulk reads past its hourly cap. Without the
# guard (no guard copy, no bun) a call is refused, never run unguarded; only
# git's credential helper always reaches the real gh. Where the marker is, it
# names ./agent-guard.bash, which signs for the agents and never the operator.
set -u

# The real gh is pinned, never looked up on PATH: there it could be the user's
# routed gh (which sends agents back here, so one call would be admitted twice),
# another omp build's shim, or a checkout's launcher.
real=@gh@

refuse() {
  printf 'gh: refused: %s, and agents never call GitHub without the quota guard (systemctl --user start atyrode-gh-guard-sync).\n' "$1" >&2
  exit 75
}

# The quota policy holds where Home Manager installs the guard's marker (dev-01),
# read from the user's system-managed profile: the account comes from the
# process's uid and the path is fixed, so no HOME or XDG_* a sandbox sets can
# move it. A host built to require the guard (dev-01: ghGuardRequired) refuses without
# the marker; elsewhere a marker that is plainly absent means no guard to go
# through, and gh is the real one. A marker this process cannot see (a broken
# link, a directory it cannot enter) is never taken for an absent one.
user=$(@id@ -un) || refuse 'this account has no name'
profile=@userProfiles@/$user
marker=$profile/libexec/atyrode/gh-guard-root
if [[ ! -e $marker && ! -L $marker ]]; then
  for step in @userProfiles@ "$profile" "$profile/libexec" "$profile/libexec/atyrode"; do
    [[ -L $step && ! -e $step ]] && refuse "the guard's marker path has a broken link ($step)"
    [[ -e $step ]] || break
    [[ -x $step ]] || refuse "the guard's marker path cannot be entered ($step)"
  done
  @ghGuardRequired@ && refuse "this host requires the guard's marker, and $marker is absent"
  exec "$real" "$@"
fi
[[ -e $marker ]] || refuse "the guard's marker is a broken link"
guardRoot=$(<"$marker") || refuse "the guard's marker is unreadable"

if [[ ${1:-} == auth ]]; then
  # A token in an agent's hands is a way around the floor (curl, a script's own client).
  for arg in "$@"; do
    if [[ $arg == token || $arg == -t || $arg == --show-token || $arg == --show-token=* ]]; then
      printf '%s\n' 'gh: refused: agents never read the GitHub token; call GitHub through gh, which keeps the shared quota floor.' >&2
      exit 1
    fi
  done
  if [[ ${2:-} == git-credential ]]; then
    # git is not behind the App: over HTTPS it still reads the operator's stored login.
    # A store folder holds no login: the agents' own, of this build or an older session's.
    [[ ${GH_CONFIG_DIR:-} == /nix/store/* ]] && unset GH_CONFIG_DIR
    exec "$real" "$@"
  fi
  printf '%s\n' "gh: refused: agents have no gh login: each call is signed by the agents' GitHub App, and the operator's login is not theirs." >&2
  exit 1
fi

# One revision for the whole call: resolve the symlink the sync swaps once. The
# root is the marker's absolute path, not one the environment names.
root=$(@readlink@ -f "$guardRoot/current" 2>/dev/null) || root=
guard=$root/scripts/ci/bin/gh
if [[ -z $root || ! -x $guard || ! -x @bunbin@/bun ]]; then
  refuse 'the quota guard is not installed'
fi

# Outside `nix develop` bun is not on PATH: the launcher gets the pinned one
# (the real gh inherits that PATH and MYPARCELLE_REAL_GH, as under nix develop).
export MYPARCELLE_REAL_GH=$real
export PATH=@bunbin@:$PATH
exec "$guard" "$@"
