#!@bash@
# shellcheck shell=bash
# The user's gh where the myParcelle quota guard is enabled. omp's agent
# processes (its bash and eval tools and whatever they start) carry one of
# these variables, the operator's own shells none: theirs go through the agent
# launcher and its guard whatever PATH their session started with.
if [[ -n ${OMP_BASH_SESSION:-}${OMPCODE:-}${PI_SESSION_ID:-}${PI_SESSION_FILE:-} ]]; then
  MYPARCELLE_REAL_GH=@gh@ exec @agentGh@ "$@"
fi
exec @gh@ "$@"
