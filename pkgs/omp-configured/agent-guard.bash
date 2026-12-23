#!@bash@
# shellcheck shell=bash
# The guard every agents' gh on this host reaches: the profile's marker names
# the tree holding this file, so the launchers of chats opened before an
# activation arrive here too. Whatever arrives is an agent's call, marker or
# not (omp's JavaScript kernel keeps none): it gets the marker on which
# myParcelle's guard asks for the App's credential, and a gh configuration with
# no login, so nothing below can sign as the operator. Then that guard, kept at
# main by the atyrode-gh-guard-sync timer.
set -u
export OMPCODE=1
# The resolver's own configuration (a launcher nested in a guarded call) names
# the broker's socket and holds a placeholder, never a login.
[[ ${GH_CONFIG_DIR:-} == /etc/github-agent-broker/gh/* ]] || export GH_CONFIG_DIR=@agentGhConfig@
guardRoot=@guardRoot@
# One revision for the whole call: resolve the symlink the sync swaps once.
guard=$(@readlink@ -f "$guardRoot/current" 2>/dev/null)/scripts/ci/bin/gh
if [[ ! -x $guard ]]; then
  printf '%s\n' 'gh: refused: the quota guard is not installed, and agents never call GitHub without it (systemctl --user start atyrode-gh-guard-sync).' >&2
  exit 75
fi
exec "$guard" "$@"
