# The voice every managed program on this machine speaks in.
#
# `atyrode apply` narrates carefully -- the argv of anything that acts, a
# reason, a verdict -- and then hands the terminal to a ceremony that dumps
# plain white text and prompts for a password with nothing to say where the
# prompt came from. The operator does not experience two programs; they
# experience one machine that goes quiet halfway through. So the narration
# lives here rather than inside the CLI, and the ceremonies source it.
#
# It carries no state of its own beyond the current step. Programs that keep a
# durable transcript replace narrate_log; the ones that do not get a no-op and
# behave identically otherwise.
#
# shellcheck shell=bash

# Replaced by callers that own a run log. Defined as a no-op so a standalone
# script narrates correctly without inventing a logging story it does not have.
narrate_log() { # message
  :
}

# Forced on or off from the test harness, which has neither a terminal nor any
# use for escape codes in an assertion.
_narrate_use_color() {
  if [[ -n "${_ATYRODE_TEST_COLOR:-}" ]]; then
    [[ "$_ATYRODE_TEST_COLOR" == 1 ]]
    return
  fi
  [[ -t 2 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != dumb ]]
}

# paint wraps text in an SGR code when colour is on, else prints it bare, so every
# colourised message degrades cleanly to plain text (e.g. paint '1;36' "text").
paint() {
  local code="$1"
  shift
  if _narrate_use_color; then printf '\033[%sm%s\033[0m' "$code" "$*"; else printf '%s' "$*"; fi
}

# The step voice has three weights, and every line below chooses one, so an
# operator glancing at a scrolling apply reads the shape before the words: a
# heading is bold cyan, an announced command is bold behind a cyan prompt, and
# everything that explains or qualifies -- the reason for a step, a detail it
# established, the elapsed time -- is muted. Muted is the bright-black palette
# entry rather than the faint attribute, because faint is the one SGR that
# terminals and renderers most often draw as ordinary text, which is exactly
# the wall of white this palette exists to break.
muted() { paint 90 "$*"; }

# Whether an AI agent's tool shell launched this command. Such a shell often
# has a pseudo-terminal, so a terminal on stdin proves nobody is reading what
# the command prints. Prints why and returns 0 under an agent, returns 1
# otherwise: an environment marker the agent harness exports, or an ancestor
# process that is an agent. Pure bash, so a probe costs no forks.
agent_context_reason() {
  local marker pid comm stat
  for marker in OMPCODE OMP_BASH_SESSION PI_TOOL_CALL_ID PI_SESSION_ID CLAUDECODE CLAUDE_CODE_ENTRYPOINT \
    CODEX_SANDBOX CODEX_THREAD_ID GEMINI_CLI ANTIGRAVITY_AGENT AGENT; do
    if [[ -n "${!marker:-}" ]]; then
      printf '%s is set' "$marker"
      return 0
    fi
  done
  pid="$PPID"
  while [[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 1 ]]; do
    comm=""
    read -r comm 2>/dev/null <"/proc/$pid/comm" || true
    case "$comm" in
      omp | claude | codex | agy | gemini | aider)
        printf 'agent process %s' "$comm"
        return 0
        ;;
    esac
    # comm may hold spaces and parentheses; the fields after the last ")" are
    # state, then the parent's pid.
    stat=""
    read -r stat 2>/dev/null <"/proc/$pid/stat" || true
    stat="${stat##*) }"
    read -r _ pid _ <<<"$stat"
  done
  return 1
}

# A detached apply has no operator, even if a wrapper supplies a terminal, and
# neither does a command an agent runs: nobody sees or answers its prompts.
# Otherwise, terminal input is enough: either output can be redirected.
interactive() {
  [[ ${apply_job_live:-true} == true ]] || return 1
  ! agent_context_reason >/dev/null || return 1
  [[ -n "${_ATYRODE_TEST_TTY:-}" ]] && return 0
  [[ -t 0 ]]
}

# Whether the progress channel is a live terminal, so a collector can choose
# between an animated line and streaming its raw output.
stderr_is_tty() {
  [[ -n "${_ATYRODE_TEST_TTY:-}" ]] && return 0
  [[ -t 2 ]]
}

# Anything that changes this machine or takes real time is printed before it
# runs, shell-quoted so what is shown can be pasted back. Read-only probing
# stays silent: an operator wants to see the four commands that act, not the
# forty that look.
show_command() {
  local rendered
  rendered="$(render_argv "$@")"
  narrate_log "run: $rendered"
  printf '%s%s %s\n' "$STEP_INDENT" "$(paint '1;36' '$')" "$(paint 1 "$rendered")" >&2
}

render_argv() {
  local rendered="" part
  for part in "$@"; do
    rendered="$rendered${rendered:+ }$(printf '%q' "$part")"
  done
  printf '%s' "$rendered"
}

# A command whose shape is shell syntax -- a pipe, a redirection -- is still
# one command to the operator, and what is announced must paste back as it
# stands. The caller composes the line from render_argv pieces so the pipe or
# the `>` stays itself instead of becoming a quoted character.
show_rendered() { # rendered-shell-line
  narrate_log "run: $1"
  printf '%s%s %s\n' "$STEP_INDENT" "$(paint '1;36' '$')" "$(paint 1 "$1")" >&2
}

run_visible() {
  local status=0
  show_command "$@"
  "$@" || status=$?
  [[ "$status" -eq 0 ]] || narrate_log "exit $status: $1"
  return "$status"
}

# A line in this program's own voice: what it found, what it wrote, what it is
# about to ask of the operator. Distinct from a command announcement, which is
# somebody else's program starting.
say() { # text
  narrate_log "$1"
  printf '%s%s\n' "$STEP_INDENT" "$1" >&2
}

# A refusal, in the same voice, naming the program that refused. Callers that
# exit afterwards do so themselves: what to do about a refusal belongs to
# whoever knows the surrounding transaction.
refuse() { # program text
  narrate_log "failed: $2"
  printf '%s %s\n' "$(paint '1;31' "$1:")" "$2" >&2
}

# Ask a yes/no question; default no unless the caller has declared a default.
#
# A terminal echoes the operator's Enter and ends the prompt line for us. A
# piped answer echoes nothing, so without this the next thing printed -- the
# command the answer just authorised -- lands on the prompt's own line.
confirm() { # question [yes]
  local terminal
  interactive || return 1
  if [[ -t 0 && ! -t 2 ]]; then
    terminal="$(tty)" || return 1
    confirm_reply "$@" 2>"$terminal"
  else
    confirm_reply "$@"
  fi
}

confirm_reply() {
  local reply default="${2:-no}" choices='[y/N]'
  [[ "$default" != yes ]] || choices='[Y/n]'
  if declare -F apply_job_waiting >/dev/null; then apply_job_waiting "$1"; fi
  printf '%s %s %s ' "$(paint 1 "${NARRATE_NAME:-atyrode}:")" \
    "$(paint 1 "$1")" "$(paint 2 "$choices")" >&2
  read -r reply || {
    if declare -F apply_job_resumed >/dev/null; then apply_job_resumed; fi
    [[ -t 0 ]] || printf '\n' >&2
    return 1
  }
  if declare -F apply_job_resumed >/dev/null; then apply_job_resumed; fi
  [[ -t 0 ]] || printf '\n' >&2
  [[ "$reply" == [yY] || "$reply" == [yY][eE][sS] || ("$default" == yes && -z "$reply") ]]
}

# --- steps --------------------------------------------------------------------
#
# Work an operator waits on is a step: it announces itself, may state the
# declaration or diagnosis that makes it necessary, and always closes with a
# verdict. Steps do not nest -- a nested one is a step of its own or a detail
# line of this one -- so the indent below is set on entry and cleared on the
# verdict rather than kept on a stack. Outside a step it is empty, so a bare
# `atyrode provision git` still prints its commands flush left.
STEP_INDENT=''
STEP_TOTAL=0
STEP_INDEX=0
STEP_PLAN=()
_step_started=0

# The plan is the same list the steps then walk, printed up front so an
# operator knows the shape of the run before the first build scrolls past.
# The labels are kept, not just the count, because an aborted run still owes a
# verdict on the steps it promised.
plan_steps() { # label...
  local index=0 label

  STEP_TOTAL=$#
  STEP_INDEX=0
  STEP_PLAN=("$@")
  printf '\n%s\n' "$(paint '1;36' 'Plan')" >&2
  for label in "$@"; do
    index=$((index + 1))
    printf '  %s %s\n' "$(paint '1;36' "$index.")" "$(muted "$label")" >&2
    narrate_log "plan $index/$STEP_TOTAL: $label"
  done
}

# A plan is a promise about what this run will do, so an abort owes the
# operator the rest of it. Without this a failure at step 1 of 4 leaves steps 2
# through 4 simply missing from the terminal, which reads as though they ran
# and said nothing rather than never having started.
step_abandon_plan() {
  local index

  [[ "$STEP_TOTAL" -gt 0 && "$STEP_INDEX" -lt "$STEP_TOTAL" ]] || return 0
  for ((index = STEP_INDEX + 1; index <= STEP_TOTAL; index++)); do
    printf '\n%s %s\n  %s\n' \
      "$(paint '1;36' "$index/$STEP_TOTAL")" "$(paint 1 "${STEP_PLAN[index - 1]}")" \
      "$(paint '1;33' 'not attempted')" >&2
    narrate_log "step $index/$STEP_TOTAL not attempted: ${STEP_PLAN[index - 1]}"
  done
  STEP_INDEX="$STEP_TOTAL"
}

step_begin() { # label
  STEP_INDEX=$((STEP_INDEX + 1))
  _step_started="$(date +%s)"
  STEP_INDENT='  '
  printf '\n%s %s\n' \
    "$(paint '1;36' "$STEP_INDEX/$STEP_TOTAL")" "$(paint 1 "$1")" >&2
  narrate_log "step $STEP_INDEX/$STEP_TOTAL: $1"
  if declare -F apply_job_progress >/dev/null; then apply_job_progress "$1"; fi
}

# Why this step exists, in the vocabulary of the thing that decided it: a
# declaration this machine has to match, or a diagnosis that was just made.
# Printed only where the answer is not already in the label.
step_why() { # text
  printf '  %s\n' "$(muted "why $1")" >&2
  narrate_log "  why: $1"
}

# A fact the step established or a file it wrote -- the detail that makes the
# verdict checkable rather than merely reassuring.
step_detail() { # text
  printf '  %s\n' "$(muted "$1")" >&2
  narrate_log "  $1"
}

# Elapsed time is a diagnostic, not a stopwatch: printed only once a step took
# long enough that an operator wondered, so the fast ones stay quiet.
_step_elapsed() {
  local seconds
  [[ "$_step_started" != 0 ]] || return 0
  seconds=$(($(date +%s) - _step_started))
  ((seconds >= 2)) || return 0
  printf ' %s' "$(muted "${seconds}s")"
}

# One line: the verdict carries the colour, and what qualifies it -- the
# detail, the time -- follows muted on the same line, so a column of verdicts
# scans top to bottom without the eye stepping down for each.
_step_end() { # painted-verdict detail
  printf '  %s%s%s\n' "$1" "${2:+ $(muted "$2")}" "$(_step_elapsed)" >&2
  STEP_INDENT=''
  _step_started=0
}

# The detail is optional: a step whose label already says everything closes on
# a bare `ok` rather than restating itself.
step_ok() { # [detail]
  local detail="${1:-}"
  narrate_log "  ok${detail:+ $detail}"
  _step_end "$(paint '1;32' 'ok')" "$detail"
}

step_skip() { # reason
  narrate_log "  skipped $1"
  _step_end "$(paint '1;33' 'skipped')" "$1"
}

step_fail() { # detail
  narrate_log "  failed $1"
  _step_end "$(paint '1;31' 'failed')" "$1"
}
