#!/usr/bin/env bash
# The CPU weight of one CI job, read from its runner container's log on stdin
# (myparcelle-ci-host.nix). The runner's Worker logs the job message GitHub
# sent it ("Job message:", then the message as indented JSON, one line per
# entry, closed by a bare "}") among its first lines, before any step of the
# job runs. Only that first record counts: a step can write to the container's
# output later, never before. Usage: myparcelle-ci-job-weight [SECONDS]
# (default 60). The runner may wait hours for its job, so the clock starts at
# the Worker's first line: from there the header must come within the Worker's
# first 100 lines, and the message must close within SECONDS and 8 MiB; at
# most 1 MiB is read before the Worker and 16 MiB after it. Past any
# without a job, nothing is printed (or `100 unread`) and the default weight
# stays. Prints `<weight> <class>`.
#
#   full-check  200  the release's full check, exactly: check.yml dispatched on
#                    release-check/<its own commit> or hotfix/<version>, with no
#                    targeted (ui_compat_*), daily, burn-in or on-request input
#   advisory     25  visual compare, review-remote captures and stories, post-merge
#                    advisory, check.yml's nightly (schedule) and daily runs,
#                    on-request dispatches (an `on_request_slot` input)
#   ordinary    100  everything else: pull-request checks, snapshot, release jobs
#   unread      100  a message that is not JSON
#
# A scheduling hint, never release authority: the ref's shape and commit are
# what the dispatch says, not proof of protected ancestry. A weight is a share
# under contention, never a cap: a wrong class costs speed, not correctness.
set -euo pipefail

deadline=${1:-60}

message=$({
  # Before the Worker: only the idle Listener's few lines, until a job comes
  # or the container ends.
  line='' seen=0
  while IFS= read -r line && [[ $line != '[WORKER '* ]]; do
    seen=$((seen + ${#line} + 1))
    ((seen <= 1048576)) || exit 0
  done
  [[ $line == '[WORKER '* ]] || exit 0
  # From the Worker's first line, every reader is under the deadline.
  { printf '%s\n' "$line" && timeout "$deadline" head -c 16777216 2>/dev/null; } | gawk '
    !/^\[WORKER / { next }
    !on && /^\[WORKER [^]]* INFO Worker\] Job message:$/ { on = 1; next }
    !on { if (++worker >= 100) exit; next }
    /^\[WORKER [^]]* INFO Worker\] / {
      sub(/^\[WORKER [^]]* INFO Worker\] /, "")
      bytes += length($0) + 1
      if (bytes > 8388608) exit
      print
      if ($0 == "}") { closed = 1; exit }
    }
    END { if (on && !closed) print "unclosed" }
  '
}) || true # the readers stop early on purpose; the writers may die of SIGPIPE
[[ -n $message ]] || exit 0

jq -r '
  # contextData: a dictionary is {"t": 2, "d": [{"k": key, "v": value}]}.
  def context: if type == "object" and .t == 2 then (.d // [] | map({(.k): (.v | context)}) | add // {}) else . end;
  # check.yml: a string input counts when non-empty, a boolean one when true.
  def given: (. // "" | tostring) != "";
  def yes: (. // false | tostring) == "true";
  (.contextData.github | context) as $github
  | ($github.ref // "") as $ref
  | ($github.event_name // "") as $event
  | ($github.event.inputs // {}) as $inputs
  | ((.fileTable // [])[0] // "" | sub("^\\.github/workflows/"; "")) as $workflow
  | if $workflow == "check.yml" and $event == "workflow_dispatch"
      and ($ref == "refs/heads/release-check/\($github.sha // "")" or ($ref | test("^refs/heads/hotfix/[^/]+$")))
      and ($ref | test("^refs/heads/(release-check/[0-9a-f]{40}|hotfix/[^/]+)$"))
      and ([$inputs | to_entries[] | select(.key | test("^ui_compat_|^on_request_slot$")) | .value | select(given)] | length) == 0
      and ($inputs.daily | yes | not) and ($inputs.burn_in | yes | not)
    then "200 full-check"
    elif ($workflow | IN("visual-compare.yml", "review-remote.yml", "post-merge-advisory.yml"))
      or ($workflow == "check.yml" and $event == "schedule")
      or ($inputs.daily | yes)
      or ($inputs.on_request_slot | given)
    then "25 advisory"
    else "100 ordinary"
    end
' <<<"$message" 2>/dev/null || echo '100 unread'
