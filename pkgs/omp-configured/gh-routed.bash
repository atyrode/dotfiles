#!@bash@
# shellcheck shell=bash
# The user's gh where the myParcelle quota guard is enabled: an agent's call
# goes through the agent launcher and its guard, the operator's own shells get
# the real gh. No single sign is in every runtime, so any one makes it an
# agent's: one of omp's markers (its shell tool has several, its Python kernel
# the session file), omp's launcher directory on PATH (its JavaScript kernel
# has no marker), or omp among the ancestors (a child whose environment was
# rebuilt, omp's own tools).
agent=${OMP_BASH_SESSION:-}${OMPCODE:-}${PI_SESSION_ID:-}${PI_SESSION_FILE:-}
[[ :$PATH: == */libexec/omp-configured/agent-path:* ]] && agent=1
pid=$PPID
while [[ -z $agent && $pid -gt 1 ]]; do
  stat=
  { IFS= read -r -d '' stat <"/proc/$pid/stat"; } 2>/dev/null
  [[ -n $stat ]] || break
  # "pid (comm) state ppid ...", where comm may hold spaces and parentheses.
  comm=${stat#*\(}
  # omp names its helpers "omp daemon", "omp tiny ...".
  [[ ${comm%\)*} == omp?( *) ]] && agent=1
  stat=${stat##*) }
  stat=${stat#* }
  pid=${stat%% *}
done
if [[ -n $agent ]]; then
  exec @agentGh@ "$@"
fi
exec @gh@ "$@"
