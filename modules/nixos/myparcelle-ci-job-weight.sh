#!/usr/bin/env bash
# The CPU weight of one CI job, read from its runner container's log on stdin
# (myparcelle-ci-host.nix). The runner's Worker logs the job message GitHub
# sent it ("Job message:", then the message as indented JSON, one line per
# entry, closed by a bare "}") before any step of the job runs. Only that
# first message counts: a step can write to the container's output later, but
# never before it. Reading stops there; prints `<weight> <class>`, or nothing
# if the runner ended without a job.
#
#   full-check  200  a release-check/<sha> or hotfix/<version> ref (the release's full check)
#   advisory     25  visual compare, review-remote captures and stories, post-merge
#                    advisory, check.yml's nightly (schedule) and daily runs, on-request
#                    dispatches (an `on_request_slot` input)
#   ordinary    100  everything else: pull-request checks, snapshot, release jobs
#   unread      100  a message that is not JSON
#
# A weight is a share under contention, never a cap: a wrong class costs speed,
# not correctness.
set -euo pipefail

message=$(awk '
  !on && /^\[WORKER [^]]* INFO Worker\] Job message:$/ { on = 1; next }
  on && /^\[WORKER [^]]* INFO Worker\] / {
    sub(/^\[WORKER [^]]* INFO Worker\] /, "")
    print
    if ($0 == "}") exit
  }
')
[[ -n $message ]] || exit 0

jq -r '
  # contextData: a dictionary is {"t": 2, "d": [{"k": key, "v": value}]}.
  def context: if type == "object" and .t == 2 then (.d // [] | map({(.k): (.v | context)}) | add // {}) else . end;
  (.contextData.github | context) as $github
  | ($github.ref // "") as $ref
  | ($github.event_name // "") as $event
  | ($github.event.inputs // {}) as $inputs
  | ((.fileTable // [])[0] // "" | sub("^\\.github/workflows/"; "")) as $workflow
  | if ($ref | test("^refs/heads/(release-check|hotfix)/")) then "200 full-check"
    elif ($workflow | IN("visual-compare.yml", "review-remote.yml", "post-merge-advisory.yml"))
      or ($workflow == "check.yml" and $event == "schedule")
      or ($inputs.daily | tostring) == "true"
      or (($inputs.on_request_slot // "") | tostring) != ""
    then "25 advisory"
    else "100 ordinary"
    end
' <<<"$message" 2>/dev/null || echo '100 unread'
