# shellcheck shell=bash
# Drives every failure branch of the WSL CI slot attestation under
# `set -euo pipefail`, using the real function definitions from the installed
# controller with a fake docker/systemctl/mountpoint. Each numbered external
# step is made to fail once. A fatal failure must print the DIAG block, then
# its cleanup line, then the FAIL line, in that order, and never an unbound
# variable. A failed pull must be retried, with timestamps.
# Usage: wsl-ci-failure-path-test.sh CONTROL HOLD_LIB FAKE_SH
set -euo pipefail
control=$1 hold_lib=$2 fake=$3
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root/bin" "$root/store/control"
for tool in docker systemctl mountpoint; do
  printf '#!%s\nexec %s %s %s "$@"\n' "$(command -v bash)" "$(command -v bash)" "$fake" "$tool" >"$root/bin/$tool"
  chmod +x "$root/bin/$tool"
done
# Every top-level function of the controller, without its dispatch code.
awk '/^[a-z_]+\(\) \{ .*; \}$/ {print; next} /^[a-z_]+\(\) [{(]$/ {copy = 1} copy {print} copy && /^[})]$/ {copy = 0}' \
  "$control" >"$root/functions.sh"
grep -q '^attest_slots() {$' "$root/functions.sh"
grep -q '^verify_slot_failed() {$' "$root/functions.sh"
: >"$root/probe"

die() {
  cat "$root/out" >&2
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

# Runs in a child bash: the overrides and globals are read by the sourced
# controller functions, and the environment comes from run().
# shellcheck disable=SC2034,SC2153,SC2329
harness() {
  local functions=$1 slots=$2
  prefix=wsltest state=$ROOT/store/control probe=$ROOT/probe
  runner_image=ghcr.io/test/runner@sha256:3333333333333333333333333333333333333333333333333333333333333333
  dind_image=docker:28-dind@sha256:4444444444444444444444444444444444444444444444444444444444444444
  # shellcheck source=/dev/null
  source "$functions"
  # shellcheck source=modules/nixos/myparcelle-ci-wsl-hold.sh
  source "$HOLD_LIB"
  # The globals the controller defines at top level, as it defines them.
  eval "$(grep -E '^attest_slot(_reported)?=' "$CONTROL")"
  # Host inspections need a real engine. Each one is still a numbered step
  # that can fail like any other.
  inject() { bash "$FAKE" inject "$@"; }
  sleep() { :; }
  slot_report() { printf 'DIAG slot %s: test snapshot\n' "$1"; }
  slot_residue() { return 1; }
  verify_worker_resources() { inject resources || fail 'engine cgroup missing'; }
  verify_core_suppression() { inject core || fail 'a crash changed the host coredump directory'; }
  container_process() { if inject process; then echo present; else echo absent; fi; }
  check_canary_stats() { inject canary; }
  stats='{}'
  reachable=(host4=127.0.0.1:1)
  attest_slots "$slots" host4=127.0.0.1:1
}

run() {
  # Usage: run FAIL_AT SLOTS [env...]; prints the status; output in $root/out.
  local at=$1 slots=$2 status=0
  shift 2
  rm -rf "$root/fake"
  mkdir -p "$root/fake"
  env "$@" FAKE_STATE="$root/fake" FAKE_FAIL_AT="$at" PATH="$root/bin:$PATH" ROOT="$root" \
    CONTROL="$control" HOLD_LIB="$hold_lib" FAKE="$fake" \
    bash -euo pipefail -c "$(declare -f harness); harness $root/functions.sh $slots" >"$root/out" 2>&1 || status=$?
  printf '%s\n' "$status"
}

status=$(run 0 3)
[[ $status == 0 && $(grep -c '^PASS: slot [123] fresh restart has no prior worker data$' "$root/out") == 3 ]] ||
  die 'clean three-slot run'
status=$(run 0 1)
[[ $status == 0 ]] || die 'clean one-slot run'
steps=$(<"$root/fake/count")
echo "clean slot run: $steps fallible steps"

# Every slot runs the same code; walk every step of one slot.
fatal=0 retried=0
for ((at = 1; at <= steps; at++)); do
  rm -f "$root/store/control"/attest-owned-*
  status=$(run "$at" 1)
  if grep -q 'unbound variable' "$root/out"; then die "step $at: unbound variable"; fi
  if [[ $status == 0 ]]; then
    # Tolerated: a readiness poll, or a pull that the retry recovered.
    grep -q '^PASS: slot 1 fresh restart' "$root/out" || die "step $at: tolerated failure but no pass"
    if grep -q 'RETRY: pull attempt 1 failed; next in 10s$' "$root/out"; then
      grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z PULL: .* attempt 2/4$' "$root/out" || die "step $at: retry without a timestamped attempt"
      retried=$((retried + 1))
    fi
    continue
  fi
  fatal=$((fatal + 1))
  order=$(grep -E '^(DIAG slot 1:|HOST: failed attestation slot 1 was cleaned up|FAIL: slot 1 did not pass)' "$root/out" |
    cut -c1-4 | tr '\n' ' ')
  [[ $order == 'DIAG HOST FAIL ' ]] || die "step $at: expected DIAG, cleanup, FAIL in order; got: $order"
  [[ ! -e $root/store/control/attest-owned-1 ]] || die "step $at: cleaned slot kept its marker"
done
((fatal > 0 && retried == 4)) || die "expected fatal failures and four recovered pulls (2 starts x 2 images), got $fatal and $retried"
echo "PASS: $fatal injected failures each printed DIAG, cleanup and FAIL in order; $retried failed pulls were retried; no unbound variable"

# An errexit three frames deep (start_dind <- verify_slot <- attest_slots),
# in slot 2: the shape of the failure that lost the third receipt's DIAG.
status=$(run 0 3)
at=$(awk '$4 == "wsltest-engine@2.service" {seen = 1} seen && $2 == "docker" && /network create/ {print $1; exit}' "$root/fake/calls")
status=$(run "$at" 3)
{ [[ $status != 0 ]] && [[ $(grep -E '^(DIAG slot 2:|HOST: failed attestation slot 2 was cleaned up|FAIL: slot 2 did not pass)' "$root/out" |
  cut -c1-4 | tr '\n' ' ') == 'DIAG HOST FAIL ' ]]; } || die 'slot 2 deep errexit'
echo 'PASS: an errexit three frames deep in slot 2 still reports and cleans up'

# A cleanup that cannot stop the engine keeps the ownership marker.
at=$(awk '$2 == "docker" && /network create/ {print $1; exit}' "$root/fake/calls")
status=$(run "$at" 1 FAKE_STOP_FAILS=1)
{ [[ $status != 0 ]] && grep -q '^HOST: slot 1 still requires cleanup; its ownership marker was retained' "$root/out" &&
  [[ -e $root/store/control/attest-owned-1 ]] && grep -q '^FAIL: slot 1 did not pass' "$root/out"; } || die 'unstoppable slot'
echo 'PASS: an unstoppable slot reports retained cleanup and keeps its marker for the next preflight'

# A pull that keeps failing stops after four attempts; a digest mismatch at once.
rm -f "$root/store/control"/attest-owned-*
cat >"$root/bin/docker" <<EOF
#!$(command -v bash)
for a; do [[ \$a != pull ]] || { echo "\${FAKE_PULL_ERROR}" >&2; exit 1; }; done
exec $(command -v bash) $fake docker "\$@"
EOF
status=$(run 0 1 'FAKE_PULL_ERROR=net/http: timeout awaiting response headers')
{ [[ $status != 0 ]] && [[ $(grep -c ' PULL: .* attempt [1-4]/4$' "$root/out") == 4 ]] &&
  grep -q 'could not pull .* after 4 attempts' "$root/out" && grep -q '^FAIL: slot 1 did not pass' "$root/out"; } ||
  die 'persistent pull failure'
status=$(run 0 1 'FAKE_PULL_ERROR=manifest digest mismatch')
{ [[ $status != 0 ]] && [[ $(grep -c ' PULL: .* attempt [1-4]/4$' "$root/out") == 1 ]] &&
  grep -q 'does not match its pinned digest' "$root/out"; } || die 'digest mismatch was retried'
echo 'PASS: pulls stop after four attempts, and a digest mismatch is never retried'
