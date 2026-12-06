# shellcheck shell=bash
# Drives the one-step WSL CI apply (wsl_ci_apply in pkgs/atyrode/lib/apply.sh)
# with a fake ci-burst, systemctl and inner apply: the order of its steps, and
# what it prints and does when the apply or the attestation does not go well.
# Usage: wsl-ci-apply-test.sh APPLY_SH CLEAN_SH GPU_CONSOLE_SH GPU_SET_TOKEN_SH GPU_APPLY_SH
set -euo pipefail
apply_lib=$1
clean_lib=$2
gpu_console=$3 gpu_set_token=$4 gpu_apply=$5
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

# Usage: run [env...] -- apply arguments; prints the status; output in $root/out.
run() {
  local status=0
  local -a settings=()
  while [[ $1 != -- ]]; do
    settings+=("$1")
    shift
  done
  shift
  rm -f "$root/calls" "$root/polls"
  ln -sfn "$root/modern" "$root/current"
  if [[ " ${settings[*]} " == *' FAKE_LEGACY=1 '* ]]; then
    ln -sfn "$root/legacy" "$root/current"
  fi
  : >"$root/result"
  [[ -z ${BASELINE:-} ]] || printf '%s\n' "$BASELINE" >"$root/result"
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
      sleep() { :; }
      source "$APPLY_LIB"
      apply_config_run() {
        if [[ -f "$ATYRODE_WSL_CI_SYSTEM/etc/atyrode/wsl-ci-render-v1" ]]; then
          wsl_ci_endpoints
          wsl_ci_apply_interlock
          if ! interactive; then wsl_ci_require_console; fi
        fi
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

touch "$root/modern/etc/atyrode/wsl-ci-render-v1"
status=$(run FAKE_TTY=no -- wsl --ref abc123)
if [[ $status != 69 || -n $(calls) ]] || ! grep -q 'retire its GPU registrations' "$root/out"; then
  die 'a headless apply could strand organization registrations'
fi
status=$(run FAKE_TTY=no FAKE_VERIFY=1 -- wsl --ref abc123)
if [[ $status != 69 ]] || ! grep -q 'WSL CI verification or switch-on is in progress' "$root/out"; then
  die 'enabled GPU generation masked the verification lease'
fi
touch "$root/enabled"
status=$(run FAKE_TTY=no -- wsl --ref abc123)
if [[ $status != 69 ]] || ! grep -q 'WSL CI burst is on; run ci-burst off first' "$root/out"; then
  die 'enabled GPU generation masked the pool-on interlock'
fi
rm -f -- "$root/enabled"
status=$(run FAKE_RESULT="$pass" -- wsl --ref abc123)
[[ $status == 0 && $(calls) == 'ci-burst apply-drain|inner apply wsl --ref abc123 env=1|' ]] ||
  die 'the console cannot drain the active GPU generation before switching'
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

# A failed profile switch does not activate anything. The outgoing
# controller must get its abort before the CLI reports the failure.
# shellcheck disable=SC2034,SC2329 # The sourced rollback reads these fixtures.
(
  mkdir -p "$root/gpu/etc/atyrode" "$root/gpu/sw/bin" "$root/cpu/bin"
  touch "$root/gpu/etc/atyrode/wsl-ci-render-v1"
  cp "$root/ci-burst" "$root/gpu/sw/bin/ci-burst"
  printf '#!%s\nexit 1\n' "$(command -v bash)" >"$root/cpu/bin/switch-to-configuration"
  chmod +x "$root/cpu/bin/switch-to-configuration"
  ln -sfn "$root/gpu" "$root/current"
  ln -sfn "$root/gpu" "$root/profile"
  ln -sfn "$root/cpu" "$root/profile-1-link"
  : >"$root/calls"
  export ROOT=$root
  # shellcheck disable=SC1090
  source "$apply_lib"
  # shellcheck disable=SC1090
  source "$clean_lib"
  test_hooks=1 EX_SOFTWARE=70
  resolve_host() { echo wsl; }
  host_json() { echo '{"activation":"nixos-wsl"}'; }
  gen_profile() { printf '%s\n' "$root/profile"; }
  nix_env() { printf '1\n2 (current)\n'; }
  activation_lock() { :; }
  actual_user() { echo fixture; }
  effective_uid() { echo 0; }
  current_system_link() { printf '%s\n' "$root/current"; }
  current_generation() { readlink -f "$(current_system_link)"; }
  disruption_analyze() { echo '{}'; }
  disruption_render() { :; }
  disruption_enforce() { :; }
  nix-env() { return 1; }
  run_visible() { "$@"; }
  die() {
    printf '%s\n' "$2" >&2
    exit "$1"
  }
  status=0
  (cmd_rollback wsl --to 1 --yes) >"$root/rollback.out" 2>&1 || status=$?
  if [[ $status != 70 || $(calls) != 'ci-burst apply-drain|ci-burst apply-abort|' ]]; then
    cat "$root/rollback.out" >&2
    exit 1
  fi
)
echo 'PASS: rollback aborts a drain if selecting the target generation fails'

# Exercise both actual entry points under a PTY without GitHub, Clan, or WSL.
mkdir -p "$root/gpu-console/bin"
cp "$gpu_console" "$root/gpu-console/myparcelle-ci-wsl-gpu-console.sh"
cp "$gpu_set_token" "$root/gpu-console/set-token.sh"
cp "$gpu_apply" "$root/gpu-console/apply.sh"
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'EOF'
case ${0##*/} in
  powershell.exe)
    if [[ $fixture_elevated == yes ]]; then exit 0; else exit 1; fi
    ;;
  git)
    if [[ ${*: -2} == 'origin refs/heads/main' ]]; then
      printf '%s\trefs/heads/main\n' "$fixture_ref"
    elif [[ ${*: -1} == --show-toplevel ]]; then
      printf '%s\n' "$fixture_console"
    else
      printf '%s\n' 'reached checkout inspection' >&2
      exit 42
    fi
    ;;
  gh)
    [[ $* == 'api --hostname github.com repos/atyrode/dotfiles/commits/main --jq .sha' ]] || exit 43
    printf '%s\n' "$fixture_github_ref"
    ;;
  atyrode)
    case $* in
      "apply wsl --ref $fixture_ref --preview-json --settings keep")
        printf 'preview\n' >>"$fixture_console/actions"
        jq -n --arg status "$fixture_disruption" --arg current "$fixture_current" --arg generation "$fixture_generation" \
          --arg fingerprint "$fixture_fingerprint" --argjson ready "$fixture_ready" \
          '{disruption:{status:$status,currentGeneration:$current,candidateGeneration:$generation,fingerprint:$fingerprint,effects:[],reasons:[]},windowsPlan:{canApply:$ready}}'
        ;;
      "apply wsl --ref $fixture_ref --expected-disruption $fixture_fingerprint --settings keep")
        printf 'apply\n' >>"$fixture_console/actions"
        ;;
      *) exit 44 ;;
    esac
    ;;
  readlink)
    [[ $* == '-f /run/current-system' ]] || exit 45
    printf '%s\n' "$fixture_active"
    ;;
esac
EOF
} >"$root/gpu-console/bin/powershell.exe"
chmod +x "$root/gpu-console/bin/powershell.exe"
ln -s powershell.exe "$root/gpu-console/bin/git"
ln -s powershell.exe "$root/gpu-console/bin/gh"
ln -s powershell.exe "$root/gpu-console/bin/atyrode"
ln -s powershell.exe "$root/gpu-console/bin/readlink"
# Intercept the installed absolute path only within this fixture process.
{
  cat <<'EOF'
function /run/current-system/sw/bin/ci-burst {
  case $* in
    status) printf '%s\n' "$fixture_attestation" >&2 ;;
    "gpu-proof $fixture_generation")
      printf 'proof\n' >>"$fixture_console/actions"
      printf '%s\n' 'PASS: WebGL2 renderer: NVIDIA RTX 3090 D3D12'
      ;;
    *) return 46 ;;
  esac
}
EOF
} >"$root/gpu-console/fixture-env"
console_ref=$(printf '%040d' 1)
console_generation=/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-nixos-system-wsl-fixture
console_previous=/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-nixos-system-wsl-previous
console_pass="attest: PASS at 2026-01-01T00:00:00Z for $console_generation"
touch "$root/gpu-console/consent"
expect_console() {
  local expected=$1 message=$2 sitting=$3 elevation=$4 status=0
  shift 4
  : >"$root/gpu-console/actions"
  env -i PATH="$root/gpu-console/bin:$PATH" SHELL="$(command -v bash)" \
    WSL_DISTRO_NAME=atyrode-nixos WSL_INTEROP=fixture fixture_console="$root/gpu-console" \
    BASH_ENV="$root/gpu-console/fixture-env" fixture_elevated="$elevation" \
    fixture_ref="$console_ref" fixture_github_ref="$console_ref" fixture_fingerprint="$(printf '%064d' 1)" \
    fixture_generation="$console_generation" fixture_current="$console_previous" fixture_active="$console_generation" \
    fixture_disruption=safe fixture_ready=true fixture_attestation="$console_pass" "$@" \
    script -qec "bash '$root/gpu-console/$sitting.sh'" /dev/null >"$root/out" 2>&1 <"$root/gpu-console/consent" || status=$?
  if [[ $status != "$expected" ]] || ! grep -Fq "$message" "$root/out"; then
    die "$sitting ($elevation, $*): expected exit $expected and $message, got $status"
  fi
}
expect_console 42 'reached checkout inspection' set-token no
expect_console 1 'Windows Terminal as Administrator' apply no
expect_console 1 'Could not verify origin/main' apply yes fixture_github_ref="$(printf '%040d' 2)"
[[ ! -s $root/gpu-console/actions ]] || die 'mismatched main must not preview or apply'
for sitting in set-token apply; do
  for outside in WSL_DISTRO_NAME=Ubuntu SSH_CONNECTION=fixture CI=true ATYRODE_AGENT_SESSION=fixture OMP_SESSION_ID=fixture; do
    expect_console 1 'not SSH, CI or an agent' "$sitting" yes "$outside"
  done
done
echo 'PASS: sitting 1 accepts a normal managed WSL terminal; sitting 2 still requires elevation'

printf 'n\n' >"$root/gpu-console/consent"
expect_console 0 'No activation requested.' apply yes
[[ $(<"$root/gpu-console/actions") == preview ]] || die 'declining must not apply or prove'
printf 'y\n' >"$root/gpu-console/consent"
expect_console 1 'The preview did not authorize this switch' apply yes fixture_disruption=blocked
[[ $(<"$root/gpu-console/actions") == preview ]] || die 'blocked preview must not apply or prove'
expect_console 1 'The preview did not authorize this switch' apply yes fixture_ready=false
[[ $(<"$root/gpu-console/actions") == preview ]] || die 'Windows refusal must not apply or prove'
expect_console 1 'active generation differs from the preview' apply yes fixture_active="$console_previous"
[[ $(<"$root/gpu-console/actions") == $'preview\napply' ]] || die 'changed generation must not be proved'
expect_console 1 'No attestation PASS for the previewed generation' apply yes fixture_attestation="attest: FAIL at 2026-01-01T00:00:00Z"
[[ $(<"$root/gpu-console/actions") == $'preview\napply' ]] || die 'failed attestation must not prove GPU'
expect_console 1 'No attestation PASS for the previewed generation' apply yes fixture_attestation="$console_pass-other"
[[ $(<"$root/gpu-console/actions") == $'preview\napply' ]] || die 'similar but different generation receipt must not prove GPU'
expect_console 0 'PASS: WebGL2 renderer: NVIDIA RTX 3090 D3D12' apply yes fixture_attestation="$console_pass; receipt unchanged"
[[ $(<"$root/gpu-console/actions") == $'preview\napply\nproof' ]] || die 'safe approved main must apply with the preview fingerprint before proof'
expect_console 0 'PASS: WebGL2 renderer: NVIDIA RTX 3090 D3D12' apply yes fixture_current="$console_generation"
[[ $(<"$root/gpu-console/actions") == $'preview\nproof' ]] || die 'already attested generation must not be reapplied'
: >"$root/gpu-console/consent"
echo 'PASS: GPU apply verifies main, checks disruption and consent, and proves only the attested candidate'

# Run the actual token prompt function under a PTY like the prepared Nix
# shell, without a remote, a credential, or a dependence on the host mount.
{
  printf '%s\n' 'set -euo pipefail' 'clan() { [[ $* == "vars set --help" ]]; }'
  sed -n '/^require_token_tmpfs() {/,/^}/p; /^prompt_and_encrypt() {/,/^}/p' "$gpu_set_token"
  printf '%s\n' 'prompt_and_encrypt'
} >"$root/gpu-console/token-tmpfs.sh"
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'EOF'
[[ $* == '-n -o FSTYPE --target /dev/shm' ]] || exit 44
printf '%s\n' "$fixture_fstype"
EOF
} >"$root/gpu-console/bin/findmnt"
chmod +x "$root/gpu-console/bin/findmnt"
expect_console 1 'A writable /dev/shm tmpfs is required' token-tmpfs no fixture_fstype=ext4 TMPDIR="$root"
if grep -Fq 'Paste the fine-grained token:' "$root/out"; then
  die 'sitting 1 prompted for the token without tmpfs'
fi
echo 'PASS: sitting 1 refuses to prompt for the token on disk-backed /dev/shm'
