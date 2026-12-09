#!@bash@
# shellcheck shell=bash
# The user's gh where the myParcelle quota guard is enabled. omp's agent
# processes (its bash and eval tools and whatever they start) carry one of
# these variables, the operator's own shells none, and omp's own GitHub tool
# runs gh as omp's direct child: those go through the agent launcher and its
# guard whatever PATH their session started with.
parent=$(@readlink@ "/proc/$PPID/exe" 2>/dev/null) || parent=
if [[ -n ${OMP_BASH_SESSION:-}${OMPCODE:-}${PI_SESSION_ID:-}${PI_SESSION_FILE:-} || $parent == */libexec/omp ]]; then
  exec @agentGh@ "$@"
fi
exec @gh@ "$@"
