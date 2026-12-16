# shellcheck shell=bash
# Drives the one-step WSL CI apply (wsl_ci_apply in pkgs/atyrode/lib/apply.sh)
# with a fake ci-burst, systemctl and inner apply: the order of its steps, and
# what it prints and does when the apply or the attestation does not go well.
# Usage: wsl-ci-apply-test.sh APPLY_SH CLEAN_SH
set -euo pipefail
apply_lib=$1 clean_lib=$2
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT

die() {
  cat "$root/out" "$root/calls" >&2 || :
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

# The controller: status prints the pool line on stdout and the attestation
# outcome (the file the fake unit writes) on stderr, as the real one does.
cat >"$root/ci-burst" <<EOF
#!$(command -v bash)
echo "ci-burst \$*" >>"\$ROOT/calls"
case "\$1" in
  status)
    [ "\${FAKE_STATUS:-off}" != fail ] || exit 1
    case "\${FAKE_STATUS:-off}" in
      off) echo 'WSL burst off: 0 active slots; operator hold=yes; configured slots=0' ;;
      on) echo 'WSL burst on: 3 active slots; operator hold=no; configured slots=3' ;;
      *) echo 'unknown controller response' ;;
    esac
    if [ -s "\$ROOT/result" ]; then cat "\$ROOT/result" >&2; fi
    echo 'Pool: OFF: no job runs on this PC.' >&2 ;;
  apply-drain) echo 'WSL burst off: no listening runners'; [ "\${FAKE_DRAIN:-ok}" = ok ] ;;
  # A legacy dispatcher supports only on/off/status, never apply verbs.
  apply-abort) echo 'WSL CI: apply did not activate; restored' ;;
  *) exit 64 ;;
esac
EOF
# The unit: active for FAKE_POLLS polls, then it has written FAKE_RESULT.
cat >"$root/systemctl" <<EOF
#!$(command -v bash)
echo "systemctl \$*" >>"\$ROOT/calls"
n=\$(cat "\$ROOT/polls" 2>/dev/null || echo "\${FAKE_POLLS:-0}")
if [ "\$n" -gt 0 ]; then echo \$((n - 1)) >"\$ROOT/polls"; echo active; exit 0; fi
if [ -n "\${FAKE_RESULT:-}" ]; then echo "\$FAKE_RESULT" >"\$ROOT/result"; fi
echo inactive
exit 3
EOF
chmod +x "$root/ci-burst" "$root/systemctl"
: >"$root/lock"
: >"$root/console-lock"
mkdir -p "$root/modern/etc/atyrode" "$root/legacy" "$root/new"
touch "$root/modern/etc/atyrode/wsl-ci-apply-drain-v1"

run() {
  local status=0 baseline=${BASELINE:-}
  local -a settings=()
  while [[ $1 != -- ]]; do
    settings+=("$1")
    case $1 in BASELINE=*) baseline=${1#BASELINE=} ;; esac
    shift
  done
  shift
  : >"$root/calls"
  rm -f "$root/polls"
  ln -sfn "$root/modern" "$root/current"
  if [[ " ${settings[*]} " == *' FAKE_LEGACY=1 '* ]]; then
    ln -sfn "$root/legacy" "$root/current"
  fi
  : >"$root/result"
  [[ -z $baseline ]] || printf '%s\n' "$baseline" >"$root/result"
  # shellcheck disable=SC2016 # The child shell expands its own script.
  env "${settings[@]}" ROOT="$root" APPLY_LIB="$apply_lib" ATYRODE_WSL_CI_LOCK="$root/lock" \
    ATYRODE_WSL_CI_CONSOLE_LOCK="$root/console-lock" \
    ATYRODE_WSL_CI_BURST="$root/ci-burst" ATYRODE_WSL_CI_SYSTEM="$root/current" \
    ATYRODE_WSL_CI_ENABLED="$root/enabled" \
    ATYRODE_SYSTEMCTL="$root/systemctl" ATYRODE_WSL_CI_ATTEST_SETTLE=0 \
    bash -euo pipefail -c '
      test_hooks=1 apply_job_worker=0 EX_UNAVAILABLE=69
      die() { shift; printf "FAIL: %s\n" "$*" >&2; exit 69; }
      interactive() { [[ ${FAKE_TTY:-yes} == yes ]]; }
      apply_systemctl_command() { printf "%s\n" "$ATYRODE_SYSTEMCTL"; }
      sleep() {
        [[ ${FAKE_CLOCK:-0} == 1 ]] || return 0
        SECONDS=$((SECONDS + $1))
        if ((SECONDS >= 180)); then
          printf "%s\n" "$FAKE_WAIT_LAST" >"$ROOT/result"
        elif ((SECONDS >= 120)); then
          printf "%s\n" "$FAKE_WAIT_SECOND" >"$ROOT/result"
        elif ((SECONDS >= 60)); then
          printf "%s\n" "$FAKE_WAIT_FIRST" >"$ROOT/result"
        fi
      }
      # Use an ordinary variable so only the simulated sleep advances time.
      unset SECONDS
      SECONDS=0
      source "$APPLY_LIB"
      apply_config_run() {
        local wsl_ci_lease arg json=0
        for arg in "$@"; do
          if [[ $arg == --json ]]; then json=1; fi
        done
        wsl_ci_endpoints
        wsl_ci_apply_interlock "$json"
        echo "inner apply $* env=${ATYRODE_WSL_CI_APPLY:-unset}" >>"$ROOT/calls"
        if [[ ${FAKE_LEGACY:-0} == 1 ]]; then
          # The old launcher remains alive with its shared lease while the
          # target CLI activates, and the auto unit needs it exclusively.
          if flock -xn "$ROOT/lock" true; then exit 70; fi
        fi
        if [[ ${FAKE_APPLY:-ok} != fail-early ]]; then ln -sfn "$ROOT/new" "$ROOT/current"; fi
        case ${FAKE_APPLY:-ok} in ok) return 0 ;; fail-early | fail-late) return 7 ;; esac
      }
      if [[ ${FAKE_LEGACY:-0} == 1 ]]; then
        exec 7<"$ROOT/lock"
        flock -sn 7
      fi
      if [[ ${FAKE_CONCURRENT:-0} == 1 ]]; then
        exec 6<"$ATYRODE_WSL_CI_CONSOLE_LOCK"
        flock -xn 6
      fi
      if [[ ${FAKE_VERIFY:-0} == 1 ]]; then
        exec 7<"$ROOT/lock"
        flock -xn 7
      fi
      apply_config "$@"
    ' wsl-apply "$@" >"$root/out" 2>&1 </dev/null || status=$?
  printf '%s\n' "$status"
}
calls() { grep -v '^systemctl\|^ci-burst status' "$root/calls" | tr '\n' '|'; }
last() { tail -n 1 "$root/out"; }
pass="attest: PASS at 2026-01-01T00:00:00Z for /nix/store/new; pool restored on (3 slots)"

status=$(run FAKE_POLLS=3 FAKE_RESULT="$pass" -- wsl --ref abc123)
{ [[ $status == 0 && $(calls) == 'ci-burst apply-drain|inner apply wsl --ref abc123 env=1|' && $(last) == "$pass" ]] &&
  grep -q 'draining the pool before applying' "$root/out" &&
  grep -q 'waiting for the post-apply attestation' "$root/out"; } || die 'the clean path'
echo 'PASS: on a terminal it drains, applies, waits for the attestation and ends on its outcome line'

status=$(run FAKE_TTY=no FAKE_RESULT="$pass" -- wsl --ref abc123)
{ [[ $status == 0 && $(calls) == 'inner apply wsl --ref abc123 env=1|' && $(last) == "$pass" ]]; } || die 'no terminal'
echo 'PASS: without a terminal it never drains, and still reports the attestation'

status=$(run FAKE_TTY=no FAKE_VERIFY=1 -- wsl --ref abc123)
if [[ $status != 69 ]] || ! grep -q 'WSL CI verification or switch-on is in progress' "$root/out"; then
  die 'apply ignored the verification lease'
fi
touch "$root/enabled"
status=$(run FAKE_TTY=no -- wsl --ref abc123)
if [[ $status != 69 ]] || ! grep -q 'WSL CI burst is on; run ci-burst off first' "$root/out"; then
  die 'apply ignored the running pool'
fi
rm -f -- "$root/enabled"

touch "$root/modern/etc/atyrode/wsl-ci-render-v1"
for mode in headless json; do
  if [[ $mode == headless ]]; then
    status=$(run FAKE_TTY=no -- wsl --ref abc123)
  else
    status=$(run -- wsl --json)
  fi
  if [[ $status != 69 || -n $(calls) ]] || ! grep -Fq 'retire its GPU registrations' "$root/out"; then
    die "$mode apply could switch away from the outgoing controller without retirement"
  fi
done
status=$(run FAKE_RESULT="$pass" -- wsl --ref abc123)
[[ $status == 0 && $(calls) == 'ci-burst apply-drain|inner apply wsl --ref abc123 env=1|' ]] ||
  die 'the console could not drain the outgoing controller before applying'
rm -f -- "$root/modern/etc/atyrode/wsl-ci-render-v1"

for argument in --dry-run --plan --preview-json --json --help; do
  status=$(run -- wsl "$argument")
  { [[ $status == 0 && $(calls) == "inner apply wsl $argument env=unset|" ]] && ! grep -q 'WSL CI' "$root/out"; } ||
    die "$argument touched the pool"
done
status=$(run ATYRODE_WSL_CI_APPLY=1 -- wsl)
{ [[ $status == 0 && $(calls) == 'inner apply wsl env=1|' ]] && ! grep -q 'WSL CI' "$root/out"; } || die 're-executed CLI drained again'
echo 'PASS: previews, plans, dry runs, --json and the re-executed CLI leave the pool alone'

status=$(run FAKE_APPLY=fail-early -- wsl)
{ [[ $status == 7 && $(calls) == 'ci-burst apply-drain|inner apply wsl env=1|ci-burst apply-abort|' ]] &&
  ! grep -q 'waiting for the post-apply attestation' "$root/out"; } || die 'an apply that activated nothing'
echo 'PASS: an apply that activated nothing restores the pool and does not wait for an attestation'

status=$(run FAKE_APPLY=fail-late FAKE_RESULT="$pass" -- wsl)
{ [[ $status == 7 && $(calls) == 'ci-burst apply-drain|inner apply wsl env=1|' && $(last) == "$pass" ]]; } || die 'a late failure'
echo 'PASS: a failure after activation keeps its exit status and still reports the attestation'

status=$(run FAKE_DRAIN=fail -- wsl)
{ [[ $status == 69 && $(calls) == 'ci-burst apply-drain|' ]] && grep -q 'nothing was applied' "$root/out"; } || die 'a drain that failed'
echo 'PASS: a drain that fails stops before anything is applied'

fail='attest: FAIL at 2026-01-01T00:00:00Z: native Windows canaries; log: /var/lib/myparcelle-ci-wsl/attest-logs/x.log'
status=$(run FAKE_RESULT="$fail" -- wsl)
{ [[ $status == 69 && $(last) == "$fail" ]] && ! grep -q 'apply-abort' "$root/calls"; } || die 'a failed attestation'
echo 'PASS: a failed attestation ends on its FAIL line with the log path and a non-zero exit'

waiting='attest: WAITING: no Windows session/WSL interop; will retry at next Windows logon'
status=$(run BASELINE="$waiting" FAKE_RESULT="$waiting" -- wsl)
{ [[ $status == 0 && $(last) == "$waiting" ]]; } || die 'waiting'
echo 'PASS: a waiting attestation is reported as WAITING'

status=$(run BASELINE="$pass" -- wsl)
{ [[ $status == 0 ]] && grep -q 'no attestation ran' "$root/out" && [[ $(calls) == *'ci-burst apply-abort|' ]]; } || die 'no attestation'
echo 'PASS: when no attestation ran it says so and puts the pool back'

status=$(run FAKE_POLLS=1000000 ATYRODE_WSL_CI_ATTEST_WAIT=0 -- wsl)
{ [[ $status == 0 ]] && grep -q 'still attesting' "$root/out" && ! grep -q 'apply-abort' "$root/calls"; } || die 'an attestation that outlasts the wait'
echo 'PASS: the wait is bounded and points to ci-burst status'

# Advance the existing sleep in five-second ticks, with each registrar state
# persisting for a minute and a final update arriving exactly at the deadline.
first='attest: WAITING: dev-01 PC registrar unreachable at first; retry 5 of 6 in 15 min'
second='attest: WAITING: dev-01 PC registrar unreachable at second; retry 6 of 6 in 15 min'
late='attest: WAITING: dev-01 PC registrar unreachable at deadline; retry scheduled'
status=$(run BASELINE="$fail" FAKE_CLOCK=1 FAKE_POLLS=1000000 \
  FAKE_WAIT_FIRST="$first" FAKE_WAIT_SECOND="$second" FAKE_WAIT_LAST="$late" \
  ATYRODE_WSL_CI_ATTEST_WAIT=180 -- wsl)
{ [[ $status == 0 && $(grep -cF "$first" "$root/out" || :) == 1 &&
$(grep -cF "$second" "$root/out" || :) == 1 &&
$(grep -cF "$late" "$root/out" || :) == 1 &&
$(grep -cF 'still attesting' "$root/out" || :) == 1 ]] &&
  grep -q 'ci-burst status' "$root/out" &&
  grep -qi 'foreground' "$root/out" && grep -qi 'background' "$root/out" &&
  ! grep -qF "$fail" "$root/out" && ! grep -q 'apply-abort' "$root/calls"; } ||
  die 'changed progress and deadline update on timeout'
echo 'PASS: repeated registrar states appear once and the deadline update survives the foreground timeout'

# The previous outcome remains at the first minute; the same new state is
# sampled at the next two minutes and again when the foreground wait expires.
status=$(run BASELINE="$fail" FAKE_CLOCK=1 FAKE_POLLS=1000000 \
  FAKE_WAIT_FIRST="$fail" FAKE_WAIT_SECOND="$first" FAKE_WAIT_LAST="$first" \
  ATYRODE_WSL_CI_ATTEST_WAIT=240 -- wsl)
{ [[ $status == 0 && $(grep -cF "$first" "$root/out" || :) == 1 &&
$(grep -cF 'still attesting' "$root/out" || :) == 1 &&
$(grep -c '^systemctl ' "$root/calls" || :) -ge 49 ]] &&
  ! grep -qF "$fail" "$root/out"; } ||
  die 'unchanged registrar progress repeated across multiple minutes'
echo 'PASS: repeated samples of one registrar state appear once and omit the stale outcome'

status=$(run BASELINE="$fail" FAKE_CLOCK=1 FAKE_POLLS=25 FAKE_RESULT="$pass" \
  FAKE_WAIT_FIRST="$first" FAKE_WAIT_SECOND="$second" FAKE_WAIT_LAST="$late" \
  ATYRODE_WSL_CI_ATTEST_WAIT=180 -- wsl)
{ [[ $status == 0 && $(last) == "$pass" &&
$(grep -cF "$first" "$root/out" || :) == 1 &&
$(grep -cF "$second" "$root/out" || :) == 1 ]] &&
  ! grep -qF "$fail" "$root/out" && ! grep -q 'still attesting' "$root/out"; } ||
  die 'changed progress before final attestation outcome'
echo 'PASS: changed progress precedes the unprefixed final outcome, not the stale previous failure'

for tty in yes no; do
  status=$(run FAKE_LEGACY=1 FAKE_TTY="$tty" BASELINE="$pass" -- wsl --ref abc123)
  { [[ $status == 0 && $(calls) == 'inner apply wsl --ref abc123 env=1|' ]] &&
    [[ $(last) == *'attestation pending; run ci-burst status'* ]] &&
    ! grep -q '^attest: PASS' "$root/out" &&
    ! grep -q '^systemctl\|^ci-burst apply-' "$root/calls"; } || die 'legacy launcher blocked or reported a stale result'
done
echo 'PASS: with the old launcher lease and off controller, apply returns pending without waiting or attempting a drain'

status=$(run FAKE_LEGACY=1 FAKE_STATUS=on -- wsl)
{ [[ $status == 69 && -z $(calls) ]] && grep -q 'run sudo ci-burst off --hold' "$root/out"; } ||
  die 'old controller with a running pool'
for controller in fail unknown; do
  status=$(run FAKE_LEGACY=1 FAKE_STATUS="$controller" -- wsl)
  [[ $status == 69 && -z $(calls) ]] || die 'old controller status failure permitted apply'
done
echo 'PASS: legacy apply refuses an on pool and failed or unrecognized controller status'

status=$(run FAKE_CONCURRENT=1 -- wsl)
{ [[ $status == 69 && -z $(calls) ]] && grep -q 'another WSL CI apply is active' "$root/out"; } ||
  die 'competing apply reached the drain or abort'
echo 'PASS: a competing terminal apply is refused before it touches the winning apply drain'

# The rollback must use the outgoing controller before touching the profile.
# shellcheck disable=SC2034,SC2329 # The sourced rollback reads these fixtures.
(
  mkdir -p "$root/outgoing/etc/atyrode" "$root/outgoing/sw/bin" "$root/cpu/bin" "$root/bin"
  touch "$root/outgoing/etc/atyrode/wsl-ci-render-v1"
  cp "$root/ci-burst" "$root/outgoing/sw/bin/ci-burst"
  printf '#!%s\nexit 0\n' "$(command -v bash)" >"$root/cpu/bin/switch-to-configuration"
  printf '#!%s\nprintf "1\\n2 (current)\\n"\n' "$(command -v bash)" >"$root/bin/nix-env"
  chmod +x "$root/cpu/bin/switch-to-configuration" "$root/bin/nix-env"
  export PATH="$root/bin:$PATH"
  ln -sfn "$root/cpu" "$root/profile-1-link"
  export ROOT=$root
  # shellcheck disable=SC1090
  source "$apply_lib"
  # shellcheck disable=SC1090
  source "$clean_lib"
  test_hooks=1 EX_UNAVAILABLE=69 EX_SOFTWARE=70
  resolve_host() { printf '%s\n' "$1"; }
  host_json() {
    case $1 in
      wsl) echo '{"activation":"nixos-wsl"}' ;;
      dev-01) echo '{"activation":"nixos"}' ;;
    esac
  }
  gen_profile() { printf '%s\n' "$root/profile"; }
  nix_env() { command nix-env "$@"; }
  activation_lock() { :; }
  actual_user() { echo fixture; }
  effective_uid() { echo 0; }
  current_system_link() { printf '%s\n' "$root/current"; }
  current_generation() { readlink -f "$(current_system_link)"; }
  disruption_analyze() { echo '{}'; }
  disruption_render() { :; }
  disruption_enforce() { :; }
  run_visible() {
    case $1 in
      nix-env)
        echo 'select profile' >>"$root/calls"
        [[ $mode != profile-fails ]] || return 1
        ln -sfn "$root/cpu" "$root/profile"
        ;;
      "$root/profile/bin/switch-to-configuration")
        echo 'activate' >>"$root/calls"
        [[ $mode != activation-fails ]] || return 1
        ln -sfn "$root/cpu" "$root/current"
        [[ $mode != late-activation-fails ]]
        ;;
      *) "$@" ;;
    esac
  }
  for mode in retire-fails profile-fails activation-fails late-activation-fails success other-host; do
    ln -sfn "$root/outgoing" "$root/profile"
    ln -sfn "$root/outgoing" "$root/current"
    : >"$root/calls"
    status=0
    requested=wsl
    if [[ $mode == other-host ]]; then requested=dev-01; fi
    if [[ $mode == retire-fails ]]; then
      export FAKE_DRAIN=fail
    else
      export FAKE_DRAIN=ok
    fi
    (
      die() {
        printf '%s\n' "$2" >&2
        exit "$1"
      }
      cmd_rollback "$requested" --to 1 --yes
    ) >"$root/out" 2>&1 || status=$?
    case $mode in
      retire-fails) expected='69:ci-burst apply-drain|' ;;
      profile-fails) expected='70:ci-burst apply-drain|select profile|ci-burst apply-abort|' ;;
      activation-fails) expected='70:ci-burst apply-drain|select profile|activate|ci-burst apply-abort|' ;;
      late-activation-fails) expected='70:ci-burst apply-drain|select profile|activate|' ;;
      success | other-host) expected='0:ci-burst apply-drain|select profile|activate|' ;;
    esac
    [[ $status:$(calls) == "$expected" ]] || die "$mode rollback did not preserve the retirement transaction"
  done
)
echo 'PASS: rollback retires with the outgoing controller and restores after a failed switch'
