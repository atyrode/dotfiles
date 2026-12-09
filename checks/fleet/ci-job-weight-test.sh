#!/usr/bin/env bash
# The CI hosts' job weight classifier (modules/nixos/myparcelle-ci-job-weight.sh)
# against runner logs shaped like the runner's own: the Worker's "Job message:"
# line, the message as indented JSON under the Worker prefix, Listener and other
# Worker lines interleaved.
set -euo pipefail
classify=$1
failures=0

# A runner log holding one job message: ref, event, workflow file, inputs (JSON).
log() {
  local ref=$1 event=$2 workflow=$3 inputs=${4:-'{}'}
  local p='[WORKER 2026-12-09 22:35:20Z INFO Worker]'
  printf '%s\n' '[RUNNER 2026-12-09 22:35:19Z INFO Terminal] WRITE LINE: 2026-12-09 22:35:19Z: Running job: x'
  printf '%s Job message:\n' "$p"
  jq -n --arg ref "$ref" --arg event "$event" --arg workflow ".github/workflows/$workflow" --argjson inputs "$inputs" '{
    fileTable: [$workflow],
    jobDisplayName: "x",
    contextData: {github: {t: 2, d: [
      {k: "ref", v: $ref},
      {k: "event_name", v: $event},
      {k: "event", v: {t: 2, d: [{k: "inputs", v: {t: 2, d: ($inputs | to_entries | map({k: .key, v: .value}))}}]}}
    ]}}
  }' | awk -v p="$p" '
    NR == 1 { print p "  {"; next }
    { print p " " $0 }
    /"jobDisplayName"/ {
      print "[RUNNER 2026-12-09 22:35:20Z INFO JobDispatcher] Successfully renew job"
      print "[WORKER 2026-12-09 22:35:20Z INFO JobServerQueue] Try to append 1 batches"
    }'
}

expect() {
  local want=$1 got
  got=$(bash "$classify")
  if [[ $got != "$want" ]]; then
    printf 'FAIL %s: want %q, got %q\n' "$2" "$want" "$got" >&2
    failures=$((failures + 1))
  fi
}

expect '200 full-check' 'release-check dispatch' < <(log refs/heads/release-check/0123abc workflow_dispatch check.yml)
expect '200 full-check' 'hotfix dispatch' < <(log refs/heads/hotfix/2026.12.1 workflow_dispatch check.yml)
expect '100 ordinary' 'pull-request check' < <(log refs/pull/4763/merge pull_request check.yml)
expect '100 ordinary' 'snapshot' < <(log refs/heads/main push main-snapshot.yml)
expect '100 ordinary' 'scheduled snapshot' < <(log refs/heads/main schedule main-snapshot.yml)
expect '25 advisory' 'visual compare' < <(log refs/pull/4763/merge pull_request visual-compare.yml)
expect '25 advisory' 'review-remote stories' < <(log refs/heads/fix/a workflow_dispatch review-remote.yml)
expect '25 advisory' 'post-merge advisory' < <(log refs/heads/main push post-merge-advisory.yml)
expect '25 advisory' 'nightly' < <(log refs/heads/main schedule check.yml)
expect '25 advisory' 'daily storybook plays' < <(log refs/heads/main workflow_dispatch check.yml '{"daily": "true"}')
expect '25 advisory' 'on-request browser lane' < <(log refs/heads/probe/x workflow_dispatch check.yml '{"on_request_slot": "2"}')
expect '200 full-check' 'full dispatch with empty inputs' < <(log refs/heads/release-check/0123abc workflow_dispatch check.yml '{"on_request_slot": "", "daily": "false"}')

# Only the first message counts: a job's step can write to the container's
# output after it, never before.
expect '25 advisory' 'a later forged message' < <(
  log refs/pull/1/merge pull_request visual-compare.yml
  log refs/heads/release-check/0123abc workflow_dispatch check.yml
)

expect '' 'no job' <<<'[RUNNER 2026-12-09 22:35:17Z INFO Runner] Listening for jobs'
expect '100 unread' 'unreadable message' < <(printf '%s\n' '[WORKER 2026-12-09 22:35:20Z INFO Worker] Job message:' \
  '[WORKER 2026-12-09 22:35:20Z INFO Worker]  {"fileTable": [' '[WORKER 2026-12-09 22:35:20Z INFO Worker] }')

((failures == 0)) || exit 1
echo 'PASS: CI job weight classes'
