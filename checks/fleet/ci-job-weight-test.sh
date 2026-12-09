#!/usr/bin/env bash
# The CI hosts' job weight classifier (modules/nixos/myparcelle-ci-job-weight.sh)
# against runner logs shaped like the runner's own: the Worker's "Job message:"
# line, the message as indented JSON under the Worker prefix, Listener and other
# Worker lines interleaved.
set -euo pipefail
classify=$1
failures=0

sha=0123456789abcdef0123456789abcdef01234567
release=refs/heads/release-check/$sha

# A runner log holding one job message: ref, event, workflow file, inputs
# (JSON), commit (default: $sha).
log() {
  local ref=$1 event=$2 workflow=$3 inputs=${4:-'{}'} commit=${5:-$sha}
  local p='[WORKER 2026-12-09 22:35:20Z INFO Worker]'
  printf '%s\n' '[RUNNER 2026-12-09 22:35:19Z INFO Terminal] WRITE LINE: 2026-12-09 22:35:19Z: Running job: x'
  printf '%s\n' '[WORKER 2026-12-09 22:35:19Z INFO Worker] Version: 2.338.2' '[WORKER 2026-12-09 22:35:19Z INFO Worker] Message received.'
  printf '%s Job message:\n' "$p"
  jq -n --arg ref "$ref" --arg event "$event" --arg workflow ".github/workflows/$workflow" --argjson inputs "$inputs" \
    --arg sha "$commit" '{
    fileTable: [$workflow],
    jobDisplayName: "x",
    contextData: {github: {t: 2, d: [
      {k: "ref", v: $ref},
      {k: "sha", v: $sha},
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
  got=$(bash "$classify" "${deadline:-60}")
  if [[ $got != "$want" ]]; then
    printf 'FAIL %s: want %q, got %q\n' "$2" "$want" "$got" >&2
    failures=$((failures + 1))
  fi
}

expect '200 full-check' 'release-check dispatch' < <(log "$release" workflow_dispatch check.yml)
expect '200 full-check' 'hotfix dispatch' < <(log refs/heads/hotfix/2026.12.1 workflow_dispatch check.yml)
expect '200 full-check' 'full dispatch with empty and false inputs' < <(log "$release" workflow_dispatch check.yml \
  '{"on_request_slot": "", "daily": "false", "burn_in": "false", "ui_compat_spec": "", "suite_shards": "4", "runner_tier": "auto"}')

# A release-shaped ref alone is not the full check.
expect '100 ordinary' 'push to a release-check branch' < <(log "$release" push check.yml)
expect '100 ordinary' 'another workflow on a release-check ref' < <(log "$release" workflow_dispatch release-record.yml)
expect '100 ordinary' 'release-check ref of another commit' < <(log "$release" workflow_dispatch check.yml '{}' \
  fedcba9876543210fedcba9876543210fedcba98)
expect '100 ordinary' 'release-check ref that is not a commit' < <(log refs/heads/release-check/x workflow_dispatch check.yml '{}' x)
expect '100 ordinary' 'targeted dispatch on a release-check ref' < <(log "$release" workflow_dispatch check.yml \
  '{"ui_compat_spec": "tests/browser/a.spec.ts"}')
expect '100 ordinary' 'burn-in dispatch on a release-check ref' < <(log "$release" workflow_dispatch check.yml '{"burn_in": "true"}')
expect '100 ordinary' 'compatibility dispatch on a release-check ref, input "false"' < <(log "$release" workflow_dispatch check.yml \
  '{"ui_compat_grep": "false"}')
expect '25 advisory' 'on-request dispatch on a release-check ref' < <(log "$release" workflow_dispatch check.yml '{"on_request_slot": "1"}')
expect '25 advisory' 'daily dispatch on a hotfix ref' < <(log refs/heads/hotfix/2026.12.1 workflow_dispatch check.yml '{"daily": true}')

expect '100 ordinary' 'pull-request check' < <(log refs/pull/4763/merge pull_request check.yml)
expect '100 ordinary' 'snapshot' < <(log refs/heads/main push main-snapshot.yml)
expect '100 ordinary' 'scheduled snapshot' < <(log refs/heads/main schedule main-snapshot.yml)
expect '25 advisory' 'visual compare' < <(log refs/pull/4763/merge pull_request visual-compare.yml)
expect '25 advisory' 'review-remote stories' < <(log refs/heads/fix/a workflow_dispatch review-remote.yml)
expect '25 advisory' 'post-merge advisory' < <(log refs/heads/main push post-merge-advisory.yml)
expect '25 advisory' 'nightly' < <(log refs/heads/main schedule check.yml)
expect '25 advisory' 'daily storybook plays' < <(log refs/heads/main workflow_dispatch check.yml '{"daily": "true"}')
expect '25 advisory' 'on-request browser lane' < <(log refs/heads/probe/x workflow_dispatch check.yml '{"on_request_slot": "2"}')

# Only the first message counts: a job's step can write to the container's
# output after it, never before.
expect '25 advisory' 'a later forged message' < <(
  log refs/pull/1/merge pull_request visual-compare.yml
  log "$release" workflow_dispatch check.yml
)

# The header must come among the Worker's first lines: a record that only
# appears later is ignored, whoever wrote it.
expect '' 'header after the Worker started' < <(
  for _ in $(seq 100); do echo '[WORKER 2026-12-09 22:35:20Z INFO JobServerQueue] Try to append 1 batches'; done
  log "$release" workflow_dispatch check.yml
)
expect '' 'no job' <<<'[RUNNER 2026-12-09 22:35:17Z INFO Runner] Listening for jobs'
expect '100 unread' 'unreadable message' < <(printf '%s\n' '[WORKER 2026-12-09 22:35:20Z INFO Worker] Job message:' \
  '[WORKER 2026-12-09 22:35:20Z INFO Worker]  {"fileTable": [' '[WORKER 2026-12-09 22:35:20Z INFO Worker] }')
# A stream that falls silent mid-message, or before the header, stops at the
# deadline (1 s here), whatever the writer does next.
silent() {
  local start=$SECONDS
  deadline=1 expect "$1" "$2"
  ((SECONDS - start <= 5)) || {
    printf 'FAIL %s: still reading after %d s\n' "$2" "$((SECONDS - start))" >&2
    failures=$((failures + 1))
  }
}
silent '100 unread' 'silent mid-message' < <(
  printf '%s\n' '[WORKER 2026-12-09 22:35:20Z INFO Worker] Job message:' '[WORKER 2026-12-09 22:35:20Z INFO Worker]  {'
  exec sleep 30
)
silent '' 'silent before the header' < <(
  printf '%s\n' '[WORKER 2026-12-09 22:35:20Z INFO Worker] Version: 2.338.2'
  exec sleep 30
)
expect '100 unread' 'message that never closes' < <(printf '%s\n' '[WORKER 2026-12-09 22:35:20Z INFO Worker] Job message:' \
  '[WORKER 2026-12-09 22:35:20Z INFO Worker]  {')
expect '100 unread' 'message over 8 MiB' < <(
  exec 2>/dev/null # the generator outlives the reader's 8 MiB stop
  printf '%s\n' '[WORKER 2026-12-09 22:35:20Z INFO Worker] Job message:' '[WORKER 2026-12-09 22:35:20Z INFO Worker]  {'
  head -c 9000000 /dev/zero | tr '\0' x | fold -w 1000 | sed 's/^/[WORKER 2026-12-09 22:35:20Z INFO Worker]   /'
  echo '[WORKER 2026-12-09 22:35:20Z INFO Worker] }'
)

((failures == 0)) || exit 1
echo 'PASS: CI job weight classes'
