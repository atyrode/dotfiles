# shellcheck shell=bash
# shellcheck disable=SC2030,SC2031 # Fixture subshells intentionally isolate bindings.
# Narrow verification of launch_slot_runner -> start_runner -> docker env handoff.
# Usage: wsl-ci-launch-test.sh SLOTS_LIB
set -euo pipefail
slots_lib=$1
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root/bin" "$root/run"

die() {
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'EOF'
set -euo pipefail
printf '%s\n' "$*" >>"$FAKE_LOG/argv"
while [[ ${1:-} == --host ]]; do shift 2; done
[[ ${1:-} == create ]] && printf '%s' "${ACTIONS_RUNNER_INPUT_JITCONFIG-__UNSET__}" >"$FAKE_LOG/env-jit" || :
EOF
} >"$root/bin/docker"
chmod +x "$root/bin/docker"

run_launch() (
  local rc=0
  rm -rf "$root/log" && mkdir -p "$root/log"
  export PATH="$root/bin:$PATH" FAKE_LOG="$root/log"
  # shellcheck disable=SC2034 # Globals read by modules/nixos/myparcelle-ci-wsl-slots.sh.
  prefix=wsltest runtime=$root/run runner_id=sha256:runner warm_bun_cache=no
  # shellcheck source=modules/nixos/myparcelle-ci-wsl-slots.sh
  source "$slots_lib"
  # shellcheck disable=SC2329 # Invoked by launch_slot_runner on refusal.
  fail() { printf 'ci-burst: %s\n' "$*" >&2; }
  launch_slot_runner "$@" >"$root/out" 2>"$root/err" || rc=$?
  exit "$rc"
)

assert_launched() {
  local slot=$1 jit=$2
  [[ ! -s $root/out && ! -s $root/err ]] || die "slot $slot: unexpected output"
  cmp -s "$root/log/env-jit" <(printf '%s' "$jit") || die "slot $slot: JIT env byte mismatch"
  grep -Fq -- "--host unix:///run/wsltest-engine-$slot/docker.sock create " "$root/log/argv" || die "slot $slot: wrong socket"
  grep -Fq -- ' --env ACTIONS_RUNNER_INPUT_JITCONFIG ' "$root/log/argv" || die "slot $slot: missing named env"
  grep -Fq -- "--host unix:///run/wsltest-engine-$slot/docker.sock start runner" "$root/log/argv" || die "slot $slot: not started"
  ! grep -Fq -- "$jit" "$root/log/argv" "$root/out" "$root/err" || die "slot $slot: JIT leaked"
}

assert_refused() {
  local label=$1
  ! run_launch "${@:2}" || die "$label: unexpectedly succeeded"
  [[ ! -e $root/log/argv && ! -e $root/log/env-jit && ! -s $root/out ]] || die "$label: started or wrote stdout"
  grep -q '^ci-burst: ' "$root/err" || die "$label: missing refusal"
  ! grep -Fq -- "$sentinel" "$root/out" "$root/err" || die "$label: secret leaked"
}

sentinel=$(printf 'synthetic-test-sentinel' | base64 -w 0)
b64_sample=$(printf '\xfb\xff\xfe{"slot":1}' | base64 -w 0)
exact_max=$(head -c 24576 /dev/zero | base64 -w 0)

ACTIONS_RUNNER_INPUT_JITCONFIG=$sentinel run_launch 1 < <(printf '%s' "$b64_sample") || die 'no-LF launch failed'
assert_launched 1 "$b64_sample"
run_launch 4 <<<"$exact_max" || die '32 KiB here-string launch failed'
assert_launched 4 "$exact_max"
printf '%s\n' 'PASS: launch_slot_runner passes exact JIT bytes by named env only'

for bad_slot in '' 0 5 01 1a '1 '; do assert_refused "bad slot $bad_slot" "$bad_slot" <<<"$sentinel"; done
max_slots=2 assert_refused 'slot > max_slots' 3 <<<"$sentinel"
assert_refused 'extra argv' 1 "$sentinel" <<<"$sentinel"
for bad_jit in '' 'abc' 'abcde' '====' 'a===' 'a=bc' 'ab-c' "${sentinel}!" "${sentinel}"$'\n'"extra" "${sentinel}"$'\n\n' $'\n'"${sentinel}" "${exact_max}A" "${exact_max}AA==" "${sentinel}${exact_max}"; do
  assert_refused 'malformed/oversize' 1 < <(printf '%s' "$bad_jit")
done
assert_refused 'embedded NUL' 1 < <(printf '%s\0%s\n' "$sentinel" extra)
ACTIONS_RUNNER_INPUT_JITCONFIG=$sentinel assert_refused 'empty stdin stale env' 1 </dev/null
printf '%s\n' 'PASS: bad slot, oversized, malformed, embedded NUL, and multiline inputs fail closed without start or leak'
