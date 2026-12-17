# shellcheck shell=bash
# shellcheck disable=SC2030,SC2031 # Fixture subshells intentionally isolate bindings.
# Two properties of the local stop that need no VM, run against the REAL functions of
# the controller (extracted from its script):
#  1. A registration lookup that did not complete is a failure, never "absent":
#     `forget` keeps its record on a GET that times out after valid JSON, an HTTP
#     error, a malformed reply and a DELETE that times out, and erases it only on a
#     confirmed removal or a confirmed absence.
#  2. The operator hold is published and compare-and-removed under one short lock:
#     a hold published while another command is between its compare and its rm is
#     never erased (and the same sequence without the lock does erase it, so the
#     test can fail).
# Usage: wsl-ci-stop-test.sh CONTROL_SH HOLD_LIB ENGINE_STOP_PY SLOTS_LIB SLOT_REPORT_LIB REPORT_LIB AUTO_LIB
set -euo pipefail
control=$1 hold_lib=$2 engine_stop=$3
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root/bin" "$root/runtime" "$root/state" "$root/store"
bash_bin=$(type -P bash)
export WSL_CI_ATTEST_LOCK=$root/attest.lock
export PATH=$root/bin:$PATH

fail() {
  printf 'ci-burst: %s\n' "$*" >&2
  exit 1
}
die() {
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

# A Nix build sandbox has no host /run. Resolve the generation through a
# fixture symlink, including all of the controller's reads of that path.
mkdir -p "$root/run" "$root/generation"
ln -s "$root/generation" "$root/run/current-system"
readlink() {
  if [[ $# == 2 && $1 == -f && $2 == /run/current-system ]]; then
    command readlink -f "$root/run/current-system"
  else
    command readlink "$@"
  fi
}

# shellcheck disable=SC1090
source "$hold_lib"
# The sandbox has no real storage to flush.
sync() { :; }
# The functions under test, taken from the controller itself.
# shellcheck disable=SC1090
source <(sed -n '/^registrar() {/,/^}/p;/^registrar_transport_lost() {/,/^}/p;/^registrar_unreached() {/,/^}/p;/^find_registration() {/,/^}/p;/^forget() {/,/^}/p;/^hold_lock() {/,/^}/p;/^hold_unlock() {/,/^}/p;/^publish_hold() {/,/^}/p;/^release_hold_if_unchanged() {/,/^}/p;/^egress_policy() {/,/^}/p;/^cut_seq() {/,/^}/p;/^epoch() {/,/^}/p;/^cut_pool() {/,/^}/p;/^lift_cut() {/,/^}/p;/^cut_locked() {/,/^}/p;/^cut_pool_if_owned() {/,/^}/p;/^attest_idle() {/,/^}/p;/^recut_if_idle() {/,/^}/p;/^cut_in_force() {/,/^}/p;/^cut_mismatch_report() {/,/^}/p;/^slot_lock() {/,/^}/p;/^reconcile_registrations() {/,/^}/p' "$control")
# shellcheck disable=SC1090
source <(sed -n '/^observe_registrar() {/,/^}/p' "$control")
# shellcheck disable=SC1090
source <(sed -n '/^prepare_registration() {/,/^}/p;/^github_capacity() {/,/^}/p' "$control")
declare -F cut_locked cut_pool_if_owned cut_in_force cut_mismatch_report cut_seq cut_pool lift_cut reconcile_registrations egress_policy registrar find_registration forget hold_lock hold_unlock publish_hold release_hold_if_unchanged >/dev/null ||
  die 'a function under test was not found in the controller'

# shellcheck disable=SC2034 # Read by the controller functions sourced above.
registrar_key=$root/registrar-key
printf 'fixture-key\n' >"$registrar_key"
export WSL_CI_REGISTRAR_HOST=fd00::1 WSL_CI_REGISTRAR_KNOWN_HOSTS=$root/known-hosts
# shellcheck disable=SC2034 # Read by the sourced controller functions.
runtime=$root/runtime
state=$root/state
# shellcheck disable=SC2034 # Read by the sourced controller functions.
store_dir=$root/store
hold=$root/store/operator-hold
# shellcheck disable=SC2034 # Read by the sourced controller functions.
request_max_time=5
name=wsl-merge-1-00000000-0000-0000-0000-000000000001
export FAKE_NAME=$name

# A fake ssh to dev-01's PC registrar: the verb and FAKE_MODE choose what it "answers" (exit 28 stands for a request
# that timed out, after valid JSON or not; 22 for a refusal).
{
  printf '#!%s\n' "$bash_bin"
  cat <<'EOF'
verb= argument=
[[ -z ${FAKE_ARGS_LOG:-} ]] || printf '%s\n' "$*" >>"$FAKE_ARGS_LOG"
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [[ ${args[i]} != wsl-pc-registrar@* ]] || { verb=${args[i + 1]:-}; argument=${args[i + 2]:-}; }
done
case $verb in
  find) verb=GET path="?name=$argument" ;;
  list) verb=GET path='?per_page=100' ;;
  delete) verb=DELETE ;;
  drain) verb=PUT ;;
  *) echo "unexpected registrar verb $verb" >&2; exit 99 ;;
esac
case "$verb:$FAKE_MODE" in
  # ssh's own failures (exit 255): a connection it could not keep, and a host key refusal.
  *:unreachable) echo "Connection timed out during banner exchange" >&2; echo "Connection to fd00::1 port 22 timed out" >&2; exit 255 ;;
  *:hostkey) echo "Host key verification failed." >&2; exit 255 ;;
  GET:timeout_after_json) echo '{"total_count":0,"runners":[]}'; exit 28 ;;
  GET:http500) exit 22 ;;
  GET:malformed) echo '{"message":"Not Found"}'; exit 0 ;;
  GET:truncated) echo '{"total_count":1,"runners":[]}'; exit 0 ;;
  GET:nameless) echo '{"total_count":1,"runners":[{"id":7,"status":"offline","busy":true}]}'; exit 0 ;;
  GET:absent) echo '{"total_count":0,"runners":[]}'; exit 0 ;;
  GET:inventory)
    printf '{"total_count":3,"runners":[{"id":7,"name":"%s","status":"offline","busy":true},{"id":9,"name":"%s","status":"online","busy":false},{"id":10,"name":"%s","status":"online","busy":true}]}\n' "$FAKE_NAME" "$FAKE_SECOND" "$FAKE_THIRD"
    ;;
  GET:ambiguous_inventory)
    printf '{"total_count":1,"runners":[{"id":9,"name":"%s","status":"online","busy":"false"}]}\n' "$FAKE_SECOND"
    ;;
  GET:busy|GET:ambiguous_busy|GET:online|GET:ok|GET:dt|GET:denied|GET:settled)
    status=offline busy=false id=7
    [[ $path != *"${FAKE_NEXT:-invalid}" ]] || id=8
    case $FAKE_MODE in
      busy) busy=true ;;
      ambiguous_busy) busy='"true"' ;;
      online) status=online busy=true ;;
      settled) [[ $id == 7 ]] || busy=true ;;
    esac
    printf '{"total_count":1,"runners":[{"id":%s,"name":"%s","status":"%s","busy":%s}]}\n' "$id" "${path##*name=}" "$status" "$busy"
    ;;
  DELETE:ok|DELETE:settled) printf 204; exit 0 ;;
  DELETE:denied) printf 403; exit 0 ;;
  DELETE:dt) exit 28 ;;
  *) echo "unexpected $verb:$FAKE_MODE" >&2; exit 99 ;;
esac
EOF
} >"$root/bin/ssh"
chmod +x "$root/bin/ssh"
[[ $(type -P ssh) == "$root/bin/ssh" ]] || die 'offline registrar fixture unavailable'

# A quiet fleet tunnel holds the first packet until WireGuard's handshake completes (an initiation every 5 s, retried
# once on loss), so the registrar's connect must outlast that: a 5 s limit could never survive one lost initiation.
FAKE_ARGS_LOG=$root/ssh-args FAKE_MODE=absent registrar find "$name" >/dev/null
connect=$(grep -o -- '-o ConnectTimeout=[0-9]*' "$root/ssh-args" | head -n 1 | cut -d= -f2)
if [[ ! $connect =~ ^[0-9]+$ ]] || ((connect < 20)); then
  die "the registrar connect limit is '$connect' s, under one lost WireGuard initiation plus its retry"
fi
printf '%s\n' 'PASS: the registrar connect outlasts a cold tunnel handshake'

# The only published fields are a fixed operation, its transport outcome and
# the marker mtime. The fixture never contacts a registrar.
observation=$state/registrar-status
observed() {
  local -a entries=("$observation"/*)
  [[ ${#entries[@]} == 1 && ${entries[0]} == "$observation/$1" &&
    -f ${entries[0]} && ! -L ${entries[0]} && $(stat -c '%a:%s' -- "${entries[0]}") == '600:0' &&
    $(stat -c %a -- "$observation") == 700 ]] || die "expected a single empty, private $1 marker"
}
(
  status=0
  FAKE_MODE=unreachable registrar find "$name" >"$root/reply" 2>"$root/error" || status=$?
  [[ $status == 75 && ! -s $root/reply ]] || die 'observer changed transport loss'
  observed find-unreachable
  status=0
  FAKE_MODE=hostkey registrar list >"$root/reply" 2>"$root/error" || status=$?
  [[ $status == 255 && ! -s $root/reply ]] || die 'observer changed registrar refusal'
  observed list-failed
  [[ $(FAKE_MODE=denied registrar delete 7) == 403 ]] || die 'observer changed a completed registrar reply'
  observed delete-answered
  # A locked or unwritable report must never block the real command or turn
  # lost contact into a successful reply.
  exec 9<"$observation"
  flock -n 9 || die 'cannot hold observation lock'
  [[ $(FAKE_MODE=absent registrar find "$name" 2>"$root/error") == '{"total_count":0,"runners":[]}' &&
  ! -s $root/error ]] || die 'a busy observer changed the response'
  observed delete-answered
  exec 9<&-
  mv "$observation" "$root/observations"
  : >"$observation"
  status=0
  FAKE_MODE=http500 registrar list >"$root/reply" 2>"$root/error" || status=$?
  [[ $status == 22 && ! -s $root/reply && ! -s $root/error ]] || die 'failed observer leaked or altered a failure'
  rm "$observation"
)
printf '%s\n' 'PASS: registrar observation is private, bounded and independent of the command outcome'

record() {
  printf '%s\n' "$name" >"$state/registration-1"
  [[ ${1:-} == id ]] && printf '7\n' >>"$state/registration-1" || :
}
kept() { [[ -s $state/registration-1 ]]; }

try() { # try MODE [id]: run forget with the fake GitHub; sets $result to its exit status
  record "${2:-}"
  result=0
  FAKE_MODE=$1 forget 1 >"$root/last" 2>&1 || result=$?
}
for mode in timeout_after_json http500 malformed truncated nameless; do
  try "$mode" id
  [[ $result != 0 ]] || die "forget succeeded on a $mode lookup"
  kept || die "forget erased the record on a $mode lookup"
done
# The same lookups at the call site that disables errexit (`||`, `!`), as a real caller has.
set -e
record
if ! FAKE_MODE=timeout_after_json forget 1 >/dev/null 2>&1; then :; fi
kept || die 'forget erased the record under a negated call site'
record
FAKE_MODE=timeout_after_json forget 1 >/dev/null 2>&1 || :
kept || die 'forget erased the record under a || call site'
# A removal that could not be confirmed keeps the record too.
record id
result=0
FAKE_MODE=dt forget 1 >/dev/null 2>&1 || result=$?
[[ $result != 0 ]] || die 'a DELETE that timed out reported success'
kept || die 'a DELETE that timed out erased the record'
# Confirmed absence and confirmed removal erase it.
try absent
[[ $result == 0 ]] || die "a confirmed absence failed: $(cat "$root/last")"
! kept || die 'a confirmed absence did not remove the record'
record id
FAKE_MODE=ok forget 1 >/dev/null 2>&1 || die 'a confirmed removal failed'
! kept || die 'a confirmed removal did not remove the record'
printf '%s\n' 'PASS: a registration lookup or removal that did not complete keeps its record (timeout after valid JSON, HTTP error, malformed reply, DELETE timeout, under || and !)'

(
  # Live (1) or unobservable (2) engine resources must prevent retirement.
  # shellcheck disable=SC2329 # Invoked by the sourced prepare_registration.
  engine_teardown() { return "${engine_receipt:-0}"; }
  export FAKE_NEXT=wsl-merge-1-00000000-0000-0000-0000-000000000002
  export FAKE_SECOND=wsl-merge-2-00000000-0000-0000-0000-000000000001
  export FAKE_THIRD=wsl-merge-3-00000000-0000-0000-0000-000000000001
  record id
  printf '%s\n' 3 >"$state/on"
  seq=$(cut_seq)
  for mode in online denied timeout_after_json ambiguous_busy; do
    FAKE_MODE=$mode prepare_registration 1 "$seq" >"$root/last" 2>&1 && die "cleanup treated $mode as safe to replace"
    kept && [[ ! -e $state/registration-1-deferred ]] || die "$mode changed ownership"
    if [[ $mode == denied ]]; then grep -Fq 'HTTP 403' "$root/last" || die 'DELETE denial was not diagnosed'; fi
  done
  for engine_receipt in 1 2; do
    FAKE_MODE=busy prepare_registration 1 "$seq" >"$root/last" 2>&1 &&
      die "replacement accepted an unconfirmed local teardown ($engine_receipt)"
    [[ $(<"$state/registration-1") == "$name"$'\n7' && ! -e $state/registration-1-deferred ]] ||
      die 'unconfirmed local teardown changed registration ownership'
  done
  unset engine_receipt
  FAKE_MODE=busy prepare_registration 1 "$seq" || die 'an offline assigned predecessor blocked a fresh start'
  [[ ! -e $state/registration-1 && $(<"$state/registration-1-deferred") == "$name"$'\n7' ]] ||
    die 'replacement lost the previous registration identity'
  printf '%s\n' "$FAKE_NEXT" 8 >"$state/registration-1"
  FAKE_MODE=busy prepare_registration 1 "$seq" && die 'cleanup allowed two deferred predecessors'
  [[ $(<"$state/registration-1-deferred") == "$name"$'\n7' && $(<"$state/registration-1") == "$FAKE_NEXT"$'\n8' ]] ||
    die 'repeated disconnect lost a registration'
  FAKE_MODE=settled prepare_registration 1 "$seq" || die 'slot failed to recover after the first assignment cleared'
  [[ ! -e $state/registration-1 && $(<"$state/registration-1-deferred") == "$FAKE_NEXT"$'\n8' ]] ||
    die 'cleanup did not replace the first deferred record after confirming the DELETE'

  record id
  printf '%s\n' "$FAKE_SECOND" 9 >"$state/registration-2"
  printf '%s\n' "$FAKE_NEXT" 8 >"$state/registration-3"
  capacity=$(FAKE_MODE=inventory github_capacity 3)
  [[ $capacity == *'1 of 3 confirmed online (1 idle, 0 busy)'*'Slot 1: offline / assigned.'*'Slot 3: absent from GitHub.'* ]] ||
    die "status counted an unrelated or offline registration: $capacity"
  capacity=$(FAKE_MODE=timeout_after_json github_capacity 3)
  [[ $capacity == 'GitHub capacity: unknown (runner inventory unavailable).' ]] ||
    die 'timed-out inventory reported a known capacity'
  capacity=$(FAKE_MODE=ambiguous_inventory github_capacity 3)
  [[ $capacity == *'0 of 3 confirmed online (0 idle, 0 busy)'*'Slot 2: unknown.'* ]] ||
    die 'non-boolean runner assignment reported a confirmed capacity'
  rm -f -- "$state"/registration-* "$state/on"
)
printf '%s\n' 'PASS: offline assigned runners defer at most one predecessor and never count as online; ambiguous cleanup retains ownership'

# 2. The hold race.
slow_rm() {
  command sleep 0.4
  command rm "$@"
}
replace_hold "$hold"
old=$(hold_id "$hold")
release_unlocked() { # the same compare-and-remove WITHOUT the lock, for the negative control
  if [[ $(hold_id "$hold") == "$1" ]]; then
    slow_rm -f -- "$hold"
  fi
}
(
  command sleep 0.15
  replace_hold "$hold"
) &
release_unlocked "$old"
wait
[[ ! -e $hold ]] || die 'the negative control did not reproduce the race (the test cannot fail)'
printf '%s\n' 'CONTROL: without the lock, a hold published between compare and rm is erased'

replace_hold "$hold"
old=$(hold_id "$hold")
# shellcheck disable=SC2329 # Shadows rm inside the sourced release function.
rm() { slow_rm "$@"; }
(
  command sleep 0.15
  publish_hold
) &
release_hold_if_unchanged "$old" || die 'the release of an unchanged hold failed'
wait
unset -f rm
[[ -e $hold ]] || die 'a hold published during a compare-and-remove was erased'
[[ $(hold_id "$hold") != "$old" ]] || die 'the published hold is not the new one'
printf '%s\n' 'PASS: a hold published during a compare-and-remove survives (one short lock)'
# A stale compare keeps a changed hold.
replace_hold "$hold"
! release_hold_if_unchanged "$old" || die 'a stale hold id removed a different hold'
[[ -e $hold ]] || die 'a stale compare erased the hold'
printf '%s\n' 'PASS: a stale hold id never removes a newer hold'

# 3. The apply lease (fd 7) survives every hold operation.
lease=$root/lease
: >"$lease"
exec 7<"$lease"
flock -x -n 7 || die 'cannot take the test lease'
replace_hold "$hold"
publish_hold
release_hold_if_unchanged "$(hold_id "$hold")" || die 'release failed'
# Another descriptor must not be able to take the lease while this one holds it.
if (
  exec 6<"$lease"
  flock -x -n 6
); then die 'a hold operation closed the apply lease (fd 7)'; fi
exec 7<&-
printf '%s\n' 'PASS: the apply lease is still held after publishing and releasing the hold'

# 4. The cutoff rules are runtime state: the attested policy is the same with and without them.
cat >"$root/bin/nft" <<EOF
#!$bash_bin
# A stateful stand-in: the last transaction decides what the cutoff chain lists.
if [[ \$1 == -f ]]; then
  printf '%s\\n' "\$2" >>"$root/nft-log"
  [[ -z \${NFT_FAIL:-} ]] || exit 1
  [[ \$2 != cut.nft || -z \${NFT_SLOW:-} ]] || command sleep "\$NFT_SLOW"
  case \$2 in cut.nft) echo cut >"$root/nft-state" ;; lift.nft) echo lift >"$root/nft-state" ;; esac
  exit 0
fi
if [[ \$* == *'list chain'* ]]; then
  if [[ \$(cat "$root/nft-state" 2>/dev/null) == cut ]]; then
    echo '{"nftables":[{"chain":{"name":"cut_out"}},{"rule":{"chain":"cut_out","expr":[{"drop":null}]}}]}'
  else
    echo '{"nftables":[{"chain":{"name":"cut_out"}}]}'
  fi
  exit 0
fi
cat "\$ROOT_NFT"
EOF
chmod +x "$root/bin/nft"
base='{"nftables":[{"metainfo":{"version":"1"}},{"chain":{"name":"cut_out","handle":1}},{"rule":{"chain":"output","handle":3,"expr":[{"accept":null}]}}]}'
cut='{"nftables":[{"metainfo":{"version":"1"}},{"chain":{"name":"cut_out","handle":1}},{"rule":{"chain":"cut_out","handle":9,"expr":[{"drop":null}]}},{"rule":{"chain":"cut_in","handle":10,"expr":[{"drop":null}]}},{"rule":{"chain":"output","handle":3,"expr":[{"accept":null}]}}]}'
printf '%s\n' "$base" >"$root/nft-base"
printf '%s\n' "$cut" >"$root/nft-cut"
ROOT_NFT=$root/nft-base
export ROOT_NFT
without=$(egress_policy)
ROOT_NFT=$root/nft-cut
with_cut=$(egress_policy)
[[ $without == "$with_cut" ]] || die 'the attested policy changes when the cutoff rules are in force'
printf '%s\n' 'PASS: the attested policy fingerprint ignores the cutoff rules'

# 5. Cut transitions. A start lifts only if no cut happened since it was admitted AND the hold is
# the one it expects, both checked under the lock of the lift.
# shellcheck disable=SC2034 # Read by the sourced controller functions.
WSL_CI_CUT_RULES=cut.nft
# shellcheck disable=SC2034 # Read by the sourced controller functions.
WSL_CI_LIFT_RULES=lift.nft
: >"$root/nft-log"
rm -f "$hold" "$runtime/lifted" "$runtime/cut-seq"
seen=$(cut_seq)
cut_pool # a stop requested while a start was under way
lift_cut "$seen" absent && die 'a lift went through although a stop was requested since admission'
[[ ! -e $runtime/lifted ]] || die 'a refused lift left the pool lifted'
seen=$(cut_seq)
lift_cut "$seen" absent || die 'a current lift was refused'
[[ -e $runtime/lifted ]] || die 'a lift did not mark the pool lifted'
cut_pool
[[ ! -e $runtime/lifted ]] || die 'a cut left the lifted mark'
# An attestation: it reserves a hold at admission and lifts only for exactly that hold.
seen=$(cut_seq)
replace_hold "$hold"
reserved=$(hold_id "$hold")
lift_cut "$seen" absent && die 'a start lifted the cut although the operator hold is set'
# The interleaving: a console off publishes a different hold and cuts between admission and the lift.
publish_hold
[[ $(hold_id "$hold") != "$reserved" ]] || replace_hold "$hold"
cut_pool
lift_cut "$seen" "$reserved" && die 'an attestation lifted a cut that a concurrent console off had requested'
# Same sequence, hold replaced without a cut: still refused.
seen=$(cut_seq)
reserved=$(hold_id "$hold")
replace_hold "$hold"
lift_cut "$seen" "$reserved" && die 'an attestation lifted although its reserved hold was replaced'
reserved=$(hold_id "$hold")
lift_cut "$seen" "$reserved" || die 'an attestation could not lift under the hold it reserved'
printf '%s\n' 'PASS: a stop or a changed hold since admission wins over a start or an attestation; each transition is one nft transaction under the lock'

# A cut that cannot be applied reports failure, releases its lock and the caller goes on stopping.
cut_status=0
NFT_FAIL=1 cut_pool 2>/dev/null || cut_status=$?
[[ $cut_status != 0 ]] || die 'a failed nft transaction was reported as a cut'
hold_lock
hold_unlock
printf '%s\n' 'PASS: a cut that cannot be applied fails without keeping the lock (off goes on stopping the units)'

# 6. Stale registrations are cleared before an attestation looks at them, with the registration
# lock ALREADY HELD by the caller (attest-reserve): no self-block.
# shellcheck disable=SC2034 # Read by the sourced controller functions.
max_slots=3
record id
slot_lock
started=$SECONDS
FAKE_MODE=ok reconcile_registrations || die 'reconcile failed on a removable registration'
((SECONDS - started < 5)) || die 'reconcile waited on a lock its caller already holds'
[[ ! -s $state/registration-1 ]] || die 'reconcile left a removable registration'
record id
(FAKE_MODE=dt reconcile_registrations) >/dev/null 2>&1 && die 'reconcile succeeded although the removal timed out'
kept || die 'reconcile erased a record it could not remove'
printf '%s\n' 'PASS: the attestation clears stale registrations under its own lock, or refuses with the record kept'

# 6b. Why a registration could not be removed decides what the attestation says and whether it may be retried:
# only an ssh connection that could not be made or kept is exit 75; a host key refusal, an assigned runner
# and any other refusal are not.
outcome() { # outcome MODE: reconcile's exit status and message with the fake GitHub
  record id
  result=0
  (FAKE_MODE=$1 reconcile_registrations) >"$root/last" 2>&1 || result=$?
  kept || die "reconcile erased a record on a $1 answer"
}
outcome unreachable
[[ $result == 75 ]] || die "an unreachable registrar exited $result, not 75"
grep -q 'Connection timed out during banner exchange' "$root/last" || die "ssh's own message was not passed on"
grep -q 'unreachable while reading' "$root/last" || die 'the unreachable registrar was not named as the cause'
outcome hostkey
[[ $result == 1 ]] || die "a host key refusal exited $result, not 1"
outcome busy
{ [[ $result == 1 ]] && grep -q 'offline but assigned to a job' "$root/last"; } || die 'an assigned runner was not named as the cause'
outcome denied
{ [[ $result == 1 ]] && grep -q 'HTTP 403' "$root/last"; } || die 'a refused DELETE was not named as the cause'
printf '%s\n' 'PASS: only a registrar connection that could not be made or kept is a retryable exit 75; host key refusals, assigned runners and refusals are not'

# 7. attest-finish -> on -> the attestation's exit trap: the trap must not cut a pool that was started
# meanwhile. Effective firewall state AND what status says are both checked.
rm -f "$hold" "$runtime/lifted" "$runtime/cut-seq" "$root/nft-state" "$state/on"
seen=$(cut_seq)
replace_hold "$hold"
reserved=$(hold_id "$hold")
lift_cut "$seen" "$reserved" "attest:$reserved" || die 'the attestation could not lift'
cut_pool # attest-finish: cuts, then releases its hold
release_hold_if_unchanged "$reserved" || die 'the hold was not released'
seen=$(cut_seq)
lift_cut "$seen" absent || die 'on could not lift after attest-finish' # a concurrent `on`
: >"$state/on"
cut_pool_if_owned "attest:$reserved" # the attestation's exit trap fires late
[[ $(cat "$root/nft-state") == lift ]] || die 'the exit trap cut a pool that on had started'
cut_in_force && die 'the firewall still cuts a started pool'
[[ -e $runtime/lifted ]] || die 'the exit trap removed the lifted mark of a started pool'
[[ -z $(cut_mismatch_report 'WSL burst on: 3 active slots; operator hold=no; configured slots=3') ]] || die 'status reports a mismatch for a healthy started pool'
printf '%s\n' 'PASS: a start after attest-finish is not cut by the late exit trap (firewall lifted, status healthy)'
# While the attestation still owns the lift, the trap does cut.
rm -f "$state/on"
cut_pool
seen=$(cut_seq)
replace_hold "$hold"
reserved=$(hold_id "$hold")
lift_cut "$seen" "$reserved" "attest:$reserved"
cut_pool_if_owned "attest:$reserved"
cut_in_force || die 'the exit trap did not cut a lift its attestation still owns'
# The status invariant, with the mismatch forced both ways.
mismatch=$(cut_mismatch_report 'WSL burst on: 3 active slots; operator hold=no; configured slots=3')
[[ $mismatch == *'reported ON but its packet cutoff is in force'* ]] || die "status did not flag an ON pool that is cut: $mismatch"
[[ -z $(cut_mismatch_report 'WSL burst off: 0 active slots; operator hold=no; configured slots=0') ]] || die 'status flagged an OFF pool that is cut'
echo lift >"$root/nft-state"
mismatch=$(cut_mismatch_report 'WSL burst off: 0 active slots; operator hold=yes; configured slots=0')
[[ $mismatch == *'OFF but its packet cutoff is lifted'* ]] || die "status did not flag an OFF pool that is lifted: $mismatch"
[[ -z $(cut_mismatch_report 'WSL burst on: 3 active slots; operator hold=no; configured slots=3') ]] || die 'status flagged an ON pool that is lifted'
printf '%s\n' 'PASS: status says so in plain words when the reported pool state and the firewall disagree'

# 8. The idle recut keeps the attestation lock through its decision AND the cut.
rm -f "$state/on" "$hold" "$runtime/lifted"
echo lift >"$root/nft-state"
: >"$runtime/lifted"
# An attestation running (holding its lock): no recut.
(
  flock 3
  command sleep 2
) 3>>"$WSL_CI_ATTEST_LOCK" &
holder=$!
command sleep 0.3
recut_if_idle
[[ $(cat "$root/nft-state") == lift && -e $runtime/lifted ]] || die 'a running attestation was recut'
wait "$holder"
# Idle: the recut cuts, and an attestation cannot take its lock while the cut is being applied.
(
  command sleep 0.4
  if flock -n 3; then echo got >"$root/probe"; else echo refused >"$root/probe"; fi
) 3>>"$WSL_CI_ATTEST_LOCK" &
probe=$!
NFT_SLOW=1 recut_if_idle
wait "$probe"
[[ $(cat "$root/probe") == refused ]] || die 'an attestation could start while the recut was being applied'
[[ $(cat "$root/nft-state") == cut ]] || die 'an idle lifted pool was not recut'
# attest-reserve answers with the hold it reserved, even if the hold file is replaced late (during
# its preflight): the real function, with its collaborators stubbed.
exec 8>&- # section 6 left the registration lock open; attest_reserve takes it itself
# shellcheck disable=SC1090
source <(sed -n '/^attest_reserve() {/,/^}/p;/^check_auto_attestation_scope() {/,/^}/p' "$control" "$7")
# shellcheck disable=SC2329 # Called by attest_reserve.
attest_caller() { :; }
# shellcheck disable=SC2329
control_lock() { :; }
# shellcheck disable=SC2329
exclude_activation() { :; }
# shellcheck disable=SC2329
burst_status() { echo 'WSL burst off: 0 active slots; operator hold=no; configured slots=0'; }
# shellcheck disable=SC2329
attest_preflight() {
  hold_id "$hold" >"$root/reserved-at-preflight"
  replace_hold "$hold" # a late replacement of the hold file
}
# shellcheck disable=SC2034 # Read by the sourced controller functions.
prefix='test'
# shellcheck disable=SC2034
store=$root/no-store
printf '#!%s\nexit 0\n' "$bash_bin" >"$root/bin/systemctl"
chmod +x "$root/bin/systemctl"
rm -f "$hold" "$runtime/lifted" "$state/on" "$state/registration-"*
echo cut >"$root/nft-state"
answer=$(attest_reserve attest-reserve "$(readlink -f /run/current-system)" absent)
[[ -n $answer && $answer == "$(cat "$root/reserved-at-preflight")" ]] || die "attest-reserve answered $answer, not the hold it reserved ($(cat "$root/reserved-at-preflight"))"
[[ $(hold_id "$hold") != "$answer" ]] || die 'the test did not replace the hold late'
[[ $(cat "$root/nft-state") == lift ]] || die 'the attestation did not lift the cutoff'
printf '%s\n' 'PASS: the idle recut holds the attestation lock through the cut; a running attestation is never recut; attest-reserve returns its captured hold'

# Exercise both actual paths against a fake running slot. The immediate
# stop must remain viable even while the graceful path waits on GitHub's lock.
(
  # shellcheck disable=SC1090
  source <(sed -n '/^control_lock() {/,/^}/p;/^control_unlock() {/,/^}/p;/^exclude_activation() {/,/^}/p;/^slot_unlock() {/,/^}/p;/^turn_off() {/,/^}/p;/^turn_off_locked() {/,/^}/p;/^stop_slots_locally() {/,/^}/p;/^cut_for_stop() {/,/^}/p;/^drain_for_apply() {/,/^}/p' "$control")
  # shellcheck disable=SC1090
  source <(sed -n '/^exclude_console_stop() {/,/^}/p;/^attest_finish() {/,/^}/p' "$control")
  # shellcheck disable=SC1090
  source <(sed -n '/^turn_on() (/,/^)/p;/^start_cancelled() {/,/^}/p;/^guard_disk() (/,/^)/p' "$control")
  # The interop guard and its restore. A fixture binfmt directory stands in for the kernel's: registering a line
  # records it and, unless the fixture refuses, makes the entry appear.
  # shellcheck disable=SC1090
  source <(sed -n '/^interop_reason=/p;/^interop_ready() {/,/^}/p;/^restore_interop() {/,/^}/p' "$control")
  interop_binfmt=$root/binfmt/WSLInterop
  mkdir "$root/binfmt"
  echo enabled >"$interop_binfmt"
  WSL_CI_BINFMT_CONF=$root/binfmt.conf
  printf '%s\n' ':Other:E::foo::/bin/foo:' ':WSLInterop:M::MZ::/run/binfmt/WSLInterop:PF' >"$WSL_CI_BINFMT_CONF"
  # shellcheck disable=SC2329 # Invoked by the sourced restore_interop.
  register_binfmt() {
    printf '%s\n' "$1" >>"$root/binfmt/registered"
    [[ ${binfmt_restorable:-1} == 1 ]] || return 1
    # Like the kernel: a name it already has is refused (EEXIST). A writer outside the lock can win that race.
    if [[ ${binfmt_outside_writer:-0} == 1 ]]; then echo enabled >"$interop_binfmt"; fi
    [[ ! -e $interop_binfmt ]] || return 1
    command sleep 0.2
    echo enabled >"$interop_binfmt"
  }
  # shellcheck disable=SC2034 # Read by the sourced turn_on: the console's `on`, as the script's own dispatch sets it.
  start_owner=manual
  # shellcheck disable=SC1090
  source <(sed -n '/^fingerprint_hash() {/,/^}/p;/^fingerprint_changes() {/,/^}/p;/^verify_fingerprint() {/,/^}/p;/^verification_refused() {/,/^}/p;/^check_verification() {/,/^}/p;/^check_slot() {/,/^}/p;/^run_slot() {/,/^}/p;/^record_registration() {/,/^}/p' "$control")
  # shellcheck source=modules/nixos/myparcelle-ci-wsl-report.sh
  source "$6"
  # shellcheck source=modules/nixos/myparcelle-ci-wsl-auto.sh
  source "$7"
  # The stop's teardown is the production census and storage receipt; only
  # the storage helper itself (no devices in the sandbox) is a stub.
  # shellcheck disable=SC1090
  source <(sed -n '/^engine_teardown() {/,/^}/p;/^storage_clean() {/,/^}/p;/^finish_engine_stop() {/,/^}/p' "$4")
  # shellcheck disable=SC2030 # Fixture scope: only this subshell's stop path reads it.
  storage=$root/bin/storage
  # shellcheck disable=SC2016 # The generated helper's $1 must stay literal.
  printf '#!%s\n[ "$1" = inspect ] && echo clean\n' "$bash_bin" >"$storage"
  chmod +x "$storage"
  # shellcheck disable=SC2329
  discard_staging() { :; }
  # shellcheck disable=SC2034 # Read by the sourced controller functions.
  activation_lease=$root/activation-lease activation_inhibit=$root/activation-inhibit
  # shellcheck disable=SC2030,SC2034 # Fixture scope of this subshell.
  store=$root/pool-store max_slots=1
  touch "$activation_lease" "$store"
  # shellcheck disable=SC2030,SC2034 # Fixture scope; read by the sourced controller.
  reserve_kib=100 slot_kib=20 registrar_key=$root/registrar-key
  # shellcheck disable=SC2329
  flock() {
    if [[ ${pause_stop:-0} == 1 && $* == 9 ]]; then
      # The console stop already published and cut, but has not taken control.
      printf 'cut\n' >&"$stop_ready"
      read -r -t 15 _ <&"$stop_resume" || die 'stop was not resumed'
    fi
    if [[ ${publish_grace_on_lock:-0} == 1 && $* == '-n 9' ]]; then
      # The other controller published ownership just before guard admission.
      printf '%s %s\n' "$(cut_seq)" 1 >"$runtime/apply-drain"
      rm -f "$state/on"
      publish_grace_on_lock=0
    fi
    if [[ ${hold_after_unlock:-0} == 1 && $* == '-u 5' ]]; then
      command flock "$@"
      printf 'operator\n' >"$hold"
      hold_after_unlock=0
      return
    fi
    command flock "$@"
  }
  # shellcheck disable=SC2329
  mountpoint() { :; }
  # shellcheck disable=SC2329
  windows_disk() {
    printf '%s\n' measured >>"$root/native-capacity"
    case ${during_probe:-} in
      stop)
        (
          cut_for_stop plain
          turn_off
        ) >"$root/stop-in-probe.log" 2>&1 ||
          die 'explicit off could not complete during the probe'
        ;;
      finish)
        grace >"$root/drain-in-probe.log" 2>&1 ||
          die 'last-worker completion could not finalize during the probe'
        ;;
    esac
    printf '%s\n' "${native_free:-120}"
  }
  # shellcheck disable=SC2329
  pool_slots() { cat "$state/on"; }
  # shellcheck disable=SC2329
  check_host() { :; }
  # shellcheck disable=SC2030,SC2034 # Read by sourced admission code.
  core_pattern=expected
  # shellcheck disable=SC2329 # Invoked by the sourced check_verification.
  read_core_pattern() {
    if [[ ${core_unreadable:-0} == 1 ]]; then return 1; fi
    printf '%s\n' "${fixture_core:-expected}"
  }
  # shellcheck disable=SC2329 # Invoked by the sourced verify_fingerprint.
  fingerprint_input() {
    if [[ ${stop_during_fingerprint:-0} == 1 ]]; then cut_for_stop plain; fi
    cat "$root/live-policy"
  }
  fixture_policy=$(printf 'kernel %064d\nnat-routes %064d' 1 2)
  changed_policy=$(printf 'kernel %064d\nnat-routes %064d' 1 3)
  printf '%s\n' "$fixture_policy" >"$root/live-policy"
  printf '%s 2\n%s\n' "$(verify_fingerprint)" "$fixture_policy" >"$state/verified"
  # shellcheck disable=SC2329
  store_capacity() { echo 2; }
  # shellcheck disable=SC2329
  capacity_slots() { echo 2; }
  # shellcheck disable=SC2329
  check_disk_reserve() { :; }
  # shellcheck disable=SC2329 # Sourced controller calls these functions.
  open_state() { :; }
  # shellcheck disable=SC2329
  slot_unit() { echo "slot@$1"; }
  # shellcheck disable=SC2329
  engine_unit() { echo "engine@$1.service"; }
  # shellcheck disable=SC2329
  slice_unit() { echo "slice@$1"; }
  # shellcheck disable=SC2329
  timeout() {
    shift
    "$@"
  }
  # shellcheck disable=SC2329
  sleep() { :; }
  # shellcheck disable=SC2329
  systemctl() {
    case "$1" in
      show)
        if [[ ${failed_peer:-0} == 1 && ${*: -1} == engine@2.service ]]; then
          echo failed
        elif [[ -e $root/settle ]]; then
          rm "$root/settle"
          echo activating
        else
          cat "$root/engine-state"
        fi
        ;;
      stop)
        printf '%s\n' "$*" >>"$root/stops"
        echo inactive >"$root/engine-state"
        ;;
      start)
        if [[ $2 == slot@* ]]; then
          printf '%s\n' "$2" >>"$root/starts"
          echo active >"$root/engine-state"
          if [[ $2 == slot@1 && ${start_race:-1} == 1 ]]; then
            # Plain off admits its cut but finds this start owns control.
            if (
              cut_for_stop plain
              turn_off
            ) 7<&- 9>&- >"$root/raced-stop.log" 2>&1; then
              die 'the racing stop unexpectedly acquired the startup lock'
            fi
            grep -q 'another toggle/verification is running' "$root/raced-stop.log" ||
              die 'the racing stop did not encounter the startup lock'
          fi
          if [[ $2 == slot@1 && ${type_exec_race:-0} == 1 ]]; then
            # Type=exec succeeds even though this attempt refuses before POST.
            slot_attempt 1 7<&- 9>&- || die "$(cat "$root/slot.log")"
            grep -q 'ci-burst: isolation verification is stale' "$root/slot.log" || die "$(cat "$root/slot.log")"
          fi
        fi
        ;;
      *) return 1 ;;
    esac
  }
  # shellcheck disable=SC2329
  find_registration() {
    echo called >>"$root/requests"
    echo '{"id":7,"busy":true}'
  }
  # shellcheck disable=SC2329
  registrar() {
    if [[ $1 == mint ]]; then
      printf 'POST\n' >>"$root/posted"
      printf '%s\n' '{"runner":{"id":7},"encoded_jit_config":"abcd"}'
    elif [[ $1 == drain && $2 == 7 ]]; then
      echo "${label_status:-200}"
    else
      echo 200
    fi
  }
  # shellcheck disable=SC2329 # Invoked by the sourced run_slot.
  open_template() { :; }
  # shellcheck disable=SC2329
  start_engine() { :; }
  # shellcheck disable=SC2329
  close_template() { :; }
  # shellcheck disable=SC2329
  start_dind() {
    if [[ ${type_exec_race:-0} == 1 ]]; then printf '%s\n' "$changed_policy" >"$root/live-policy"; fi
  }
  # shellcheck disable=SC2329
  start_runner() { printf '%s\n' "$1" >>"$root/runners"; }
  # shellcheck disable=SC2329
  wait_runner() { :; }
  slot_attempt() (
    set +e
    (
      set -e
      run_slot "$1"
    ) >"$root/slot.log" 2>&1
    [[ $? == 1 ]]
  )
  # shellcheck disable=SC2329
  container_process() { echo present; }
  # shellcheck disable=SC2329
  slot_docker() {
    [[ $2 == wait && $(cat "$root/nft-state") == lift && ! -s $root/stops ]] ||
      die 'graceful drain cut or stopped before its worker finished'
    if [[ ${worker_result:-ok} == failed-empty ]]; then
      echo failed >"$root/engine-state"
      return 125
    elif [[ ${worker_result:-ok} != ok && ${worker_result:-ok} != takeover ]]; then
      return 124
    fi
    if [[ ${worker_result:-ok} == takeover ]]; then
      (
        hold_lock
        replace_hold "$hold"
        write_marker 1 taken "$(hold_id "$hold")"
        hold_unlock
      )
    fi
    echo inactive >"$root/engine-state"
  }
  prepare_job() {
    rm -f "$root/stops" "$root/requests" "$state/draining" "$runtime/apply-drain"
    touch "$activation_inhibit" "$apply_marker" "$runtime/lifted"
    printf '%s\n' 1 >"$state/on"
    printf '%s\n' "$name" 7 >"$state/registration-1"
    echo active >"$root/engine-state"
    echo lift >"$root/nft-state"
  }
  grace() (
    control_lock
    drain_for_apply "$(cut_seq)"
  )

  prepare_job
  seq=$(cut_seq)
  generation=$(readlink -f /run/current-system)
  replace_hold "$hold"
  write_marker 1 taken "$(hold_id "$hold")"
  record=$(auto_record_id)
  request=$generation$'\n'fixture-request$'\n'$record
  printf '%s\n' "$request" >"$auto_request"
  if (
    set -e
    worker_result=takeover
    control_lock
    drain_for_apply "$seq" "$generation" "$request" "$record"
  ) >"$root/takeover.log" 2>&1; then
    die 'superseded automatic drain cut the pool'
  fi
  grep -Fq 'an apply superseded the attestation drain' "$root/takeover.log"
  if ! { [[ $(cut_seq) == "$seq" && $(<"$root/nft-state") == lift && ! -s $root/stops &&
  $(auto_record_id) != "$record" ]] && marker_valid; }; then
    die 'outgoing worker modified the successor drain'
  fi
  rm -f "$hold" "$apply_marker" "$auto_request"
  echo 'PASS: long automatic drain rechecks record ownership before cutting, even at the same stop epoch'

  # Run the production census against fixture systemd properties and a
  # cgroup tree. Both dispatch paths must keep activation inhibited if the
  # actual verifier cannot certify that teardown is complete.
  # shellcheck disable=SC2030,SC2034 # Fixture scope; read by the sourced controller.
  WSL_CI_ENGINE_STOP=$engine_stop
  # shellcheck disable=SC2329
  python3() {
    command python3 -B - "$1" "$2" "$root" "${census:-empty}" <<'PY'
import importlib.util
from pathlib import Path
import subprocess
import sys
from types import SimpleNamespace

file, unit, root, census = sys.argv[1:]
spec = importlib.util.spec_from_file_location('engine_stop', file)
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)
probe.CGROUP = Path(root) / 'cgroup'
probe.CGROUP.mkdir(exist_ok=True)
group = probe.CGROUP / 'system.slice' / unit
group.mkdir(parents=True, exist_ok=True)
(probe.CGROUP / 'cgroup.controllers').touch()
events = group / 'cgroup.events'
events.write_text('populated 0\n')
if census == 'descendant':
    child = group / 'child'
    child.mkdir(exist_ok=True)
    (group / 'cgroup.procs').write_text('')
    (child / 'cgroup.procs').write_text('123\n')
    events.write_text('populated 1\n')
elif census == 'unavailable':
    events.unlink()
active = 'failed' if unit == 'engine@2.service' else (Path(root) / 'engine-state').read_text().strip()
substate, result, pid = {'failed': ('failed', 'timeout', 0), 'inactive': ('dead', 'success', 0), 'active': ('running', 'success', 123)}[active]
properties = f'Id={unit}\nLoadState=loaded\nActiveState={active}\nSubState={substate}\nResult={result}\nMainPID={pid}\nControlPID=0\nControlGroup=\nSlice=system.slice\n'
probe.subprocess.run = lambda *args, **kwargs: SimpleNamespace(stdout=properties)
try:
    sys.exit(0 if probe.snapshot(unit) else 1)
except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
    print(f'{unit}: teardown observation unavailable: {error}', file=sys.stderr)
    sys.exit(2)
PY
  }

  for path in graceful explicit; do
    for mode in descendant unavailable; do
      prepare_job
      if (
        census=$mode
        if [[ $path == graceful ]]; then
          grace
        else
          cut_for_stop plain
          turn_off
        fi
      ) >"$root/unsafe-teardown.log" 2>&1; then
        die "$path teardown accepted a $mode census"
      fi
      [[ -e $activation_inhibit && -e $state/draining && ! -e $state/on &&
        $(cat "$root/nft-state") == cut ]] || die "$path teardown cleared the interlock after $mode census"
      if [[ $mode == descendant ]]; then
        grep -q '"child":123' "$root/unsafe-teardown.log" || die 'missing descendant evidence'
      else
        grep -q 'cannot verify teardown' "$root/unsafe-teardown.log" || die 'missing unavailable-census diagnosis'
      fi
      if grep -q '^Slots stopped\.' "$root/unsafe-teardown.log"; then die 'unconfirmed teardown claimed success'; fi
    done
  done
  printf '%s\n' 'PASS: graceful apply and explicit off both retain the interlock for a nested worker or unreadable census'

  prepare_job
  touch "$root/settle"
  grace >"$root/grace.log"
  grep -q 'waiting for 1 running job' "$root/grace.log" || die 'job wait was not announced'
  [[ $(cat "$root/nft-state") == cut && -s $root/stops && ! -e $activation_inhibit ]] || die 'completed job did not allow local teardown'
  [[ -f $state/registration-1 ]] || die 'the drain erased a registration without reconciliation'
  printf '%s\n' 'PASS: graceful maintenance retries a settling slot and cuts only after its worker exits'

  prepare_job
  if label_status=404 grace >"$root/failed-relabel.log" 2>&1; then
    die 'a 404 drained a still-present CPU registration'
  fi
  if [[ -s $root/stops || ! -f $state/registration-1 ]] ||
    ! grep -Fq 'cannot drain registration 7 (HTTP 404)' "$root/failed-relabel.log"; then
    die 'the drain did not leave the registered CPU worker running after a failed label change'
  fi

  prepare_job
  # Slot 1 is busy; slot 2 was already failed/timeout before apply.
  max_slots=2 failed_peer=1 grace >"$root/failed-peer.log" 2>&1
  [[ -s $root/stops && ! -e $activation_inhibit && $(cat "$root/nft-state") == cut ]] ||
    die 'already-failed but empty peer prevented graceful teardown'
  grep -q '^engine@2.service: failed/failed result=timeout .* populated=0' "$root/failed-peer.log" ||
    die 'already-failed peer was not certified by the production census'
  printf '%s\n' 'PASS: graceful maintenance accepts an already-failed empty peer while another slot drains'

  prepare_job
  worker_result=failed-empty grace >"$root/failed-wait.log" 2>&1
  grep -q '^engine@1.service: failed/failed result=timeout .* populated=0' "$root/failed-wait.log" ||
    die 'Docker wait error did not require a successful census'
  [[ -s $root/stops && ! -e $activation_inhibit ]] || die 'a certified empty engine after Docker wait error prevented teardown'
  printf '%s\n' 'PASS: Docker wait errors only settle a slot after the production census verifies it empty'

  for mode in descendant unavailable; do
    prepare_job
    if failed_peer=1 max_slots=2 census=$mode grace >"$root/unsafe-peer.log" 2>&1; then
      die "graceful observation accepted an already-failed peer with a $mode census"
    fi
    grep -q 'cannot confirm failed slot 2 is empty' "$root/unsafe-peer.log" ||
      die 'graceful observation did not diagnose the uncertified failed peer'
    [[ ! -e $root/stops && -e $activation_inhibit && $(cat "$root/nft-state") == lift ]] ||
      die 'uncertified failed peer caused premature teardown or activation'
  done
  printf '%s\n' 'PASS: an already-failed peer with live descendants or an unreadable census blocks graceful teardown'

  prepare_job
  status=0
  set +e
  (
    set -e
    worker_result=timeout grace
  ) >"$root/grace.log" 2>&1
  status=$?
  set -e
  [[ $status != 0 && $(cat "$root/nft-state") == lift && ! -e $root/stops &&
  -e $state/draining && -e $activation_inhibit ]] || die 'timed-out graceful drain cut, stopped, or permitted activation'
  recut_if_idle
  [[ $(cat "$root/nft-state") == lift ]] || die 'status recut a timed-out graceful drain with a live worker'
  printf '%s\n' 'PASS: timeout leaves the worker running, traffic lifted, and activation blocked'

  prepare_job
  exec 6>"$runtime/registrations"
  flock 6
  grace >"$root/grace.log" 2>&1 6>&- &
  drain_pid=$!
  for ((attempt = 0; attempt < 100; attempt++)); do
    if [[ -e $runtime/apply-drain ]] && flock -n "$runtime/control" true; then break; fi
    command sleep 0.02
  done
  [[ -e $runtime/apply-drain && $attempt -lt 100 ]] || die 'drain never entered the blocked registration wait'
  (
    cut_for_stop plain
    turn_off
  ) >"$root/stop.log"
  [[ $(cat "$root/nft-state") == cut && -s $root/stops && ! -e $apply_marker &&
  ! -e $activation_inhibit && ! -e $root/requests ]] || die 'explicit stop waited on GitHub or did not cancel restore'
  flock -u 6
  exec 6>&-
  if wait "$drain_pid"; then die 'the preempted graceful drain returned success'; fi
  if ! grep -q 'a stop superseded the apply drain' "$root/grace.log"; then
    cat "$root/grace.log" >&2
    die 'graceful drain did not recognize the stop'
  fi
  printf '%s\n' 'PASS: explicit stop preempts a blocked graceful drain without a registration call and cancels restore'

  prepare_job
  touch "$state/draining"
  publish_grace_on_lock=1 guard_disk
  [[ $(cat "$root/native-capacity") == measured && ! -e $root/stops &&
  $(cat "$root/nft-state") == lift ]] || die 'healthy graceful drain skipped disk check or stopped a worker'
  native_free=119 guard_disk
  [[ -s $root/stops && $(cat "$root/nft-state") == cut && ! -e $activation_inhibit &&
  ! -e $apply_marker && ! -e $runtime/apply-drain && ! -e $root/requests ]] ||
    die 'native reserve stop left a draining worker or pending restore'
  printf '%s\n' 'PASS: healthy drains keep jobs running; low native disk reserve still cuts and stops locally'

  # Another distro removed the WSLInterop entry: the guard restores it from this generation and measures as usual.
  prepare_job
  touch "$state/draining"
  rm -f "$interop_binfmt" "$root/binfmt/registered"
  publish_grace_on_lock=1 guard_disk 2>"$root/guard.err"
  [[ $(head -n 1 "$interop_binfmt") == enabled && ! -s $root/stops && $(cat "$root/nft-state") == lift ]] ||
    die 'a restorable interop entry stopped a healthy drain'
  grep -q 'WSLInterop binfmt missing); re-registering it' "$root/guard.err" || die 'the interop restore was not reported'
  [[ $(cat "$root/binfmt/registered") == ':WSLInterop:M::MZ::/run/binfmt/WSLInterop:PF' ]] ||
    die "the restore registered something else: $(cat "$root/binfmt/registered")"
  # It cannot be restored: no probe runs (another handler could answer it), capacity is unavailable, the pool still
  # stops, and the reason names interop, not the disk. The probe would have reported a healthy disk.
  rm -f "$interop_binfmt"
  probes=$(wc -l <"$root/native-capacity")
  binfmt_restorable=0 publish_grace_on_lock=1 guard_disk 2>"$root/guard.err"
  [[ $(wc -l <"$root/native-capacity") == "$probes" ]] || die 'the probe ran without interop'
  [[ -s $root/stops && $(cat "$root/nft-state") == cut ]] || die 'missing interop did not fail closed'
  grep -qF 'Windows interop unavailable (WSLInterop binfmt missing, and re-registering it failed); restart the WSL distribution (failing closed: the pool stops)' "$root/guard.err" ||
    die "missing interop was reported as: $(cat "$root/guard.err")"
  ! grep -q 'disk/network guard' "$root/guard.err" || die 'missing interop was blamed on the disk'
  echo enabled >"$interop_binfmt"
  # Two callers find it missing at once (a restarting slot and the disk guard): one registers, the other finds it
  # restored under the lock; both succeed, and the entry is registered exactly once.
  rm -f "$interop_binfmt" "$root/binfmt/registered"
  restore_interop 2>/dev/null &
  first=$!
  restore_interop 2>/dev/null &
  second=$!
  wait "$first" || die 'the first concurrent restore failed'
  wait "$second" || die 'the second concurrent restore failed'
  [[ $(wc -l <"$root/binfmt/registered") == 1 && $(head -n 1 "$interop_binfmt") == enabled ]] ||
    die "concurrent restores registered $(wc -l <"$root/binfmt/registered") times"
  # A writer outside the lock won: the kernel refuses ours with EEXIST, and that is success, not a failure.
  rm -f "$interop_binfmt"
  binfmt_outside_writer=1 restore_interop 2>/dev/null || die 'EEXIST from a restored entry was taken as a failure'
  printf '%s\n' 'PASS: a missing WSLInterop entry is restored, or stops the pool for that reason, never as a disk shortfall'

  prepare_job
  rm "$state/on"
  touch "$state/draining"
  printf '%s %s\n' "$(cut_seq)" 1 >"$runtime/apply-drain"
  replace_hold "$hold"
  before_hold=$(hold_id "$hold")
  during_probe=stop guard_disk
  [[ $(cat "$root/engine-state") == inactive && -s $root/stops &&
  $(cat "$root/nft-state") == cut && ! -e $state/on && ! -e $state/draining &&
  ! -e $activation_inhibit && ! -e $apply_marker && ! -e $runtime/apply-drain &&
  $(hold_id "$hold") == "$before_hold" ]] || die 'explicit off during a healthy probe did not fully stop the held pool'
  printf '%s\n' 'PASS: explicit off during the native probe completes teardown and preserves the operator hold'

  prepare_job
  rm "$state/on"
  touch "$state/draining"
  printf '%s %s\n' "$(cut_seq)" 1 >"$runtime/apply-drain"
  during_probe=finish guard_disk
  [[ $(cat "$root/engine-state") == inactive && -s $root/stops &&
  $(cat "$root/nft-state") == cut && ! -e $state/on && ! -e $state/draining &&
  ! -e $activation_inhibit && -e $apply_marker && ! -e $runtime/apply-drain &&
  $(hold_id "$hold") == "$before_hold" ]] || die 'graceful drain during the probe did not complete with its restore intent'
  printf '%s\n' 'PASS: the last worker can finish and finalize the drain during the native probe without losing the hold or restore record'

  rm -f "$root/stops" "$hold"
  printf 'holdid=restore-nonce\n' >"$apply_marker"
  # shellcheck disable=SC2034 # Read by the sourced teardown function.
  max_slots=2
  status=0
  set +e
  (
    set -e
    turn_on restore restore-nonce
  ) >"$root/restore.log" 2>&1
  status=$?
  set -e
  [[ $status == 3 && $(cat "$root/starts") == slot@1 && -s $root/stops &&
  $(cat "$root/nft-state") == cut && ! -e $state/on && ! -e $activation_inhibit ]] ||
    {
      cat "$root/restore.log" >&2
      die 'a stop during restore startup did not tear down the pool'
    }
  if grep -q 'WSL burst on:' "$root/restore.log"; then die 'cancelled restore reported success'; fi
  printf '%s\n' 'PASS: plain off after lift and during first slot startup prevents the next slot and leaves the pool off'

  # A verified fingerprint can stop matching after PASS. Restore and a
  # subsequent normal start both refuse it without lifting the cutoff.
  rm -f "$root/starts"
  printf 'prior=2\nhold=taken\nholdid=restore-nonce\n' >"$apply_marker"
  printf 'restore-nonce\n' >"$hold"
  printf '%s\n' "$changed_policy" >"$root/live-policy"
  receipt=$(<"$state/verified")
  restore_on restore-nonce
  [[ $restore_note == *'restoring the pool failed: ci-burst: isolation verification is stale' &&
    $(<"$state/verified") == "$receipt" && ! -e $root/starts && ! -e $state/on &&
    $(<"$root/nft-state") == cut && ! -e $hold ]] || die 'stale restore changed admission'
  off='WSL burst off: 0 active slots; operator hold=no; configured slots=0'
  held='WSL burst off: 0 active slots; operator hold=yes; configured slots=0'
  report=$(start_report "$off")
  [[ $report == 'Receipt admission: stale'*'even if the last attestation passed'* ]] ||
    die 'status did not separate the receipt block from the historical PASS'
  [[ $(<"$store_dir/start-blocked") == $'stale\nnat-routes' && $report != *'0000000000000003'* ]] ||
    die 'the local diagnostic did not name just the changed component'
  status=0
  turn_on >"$root/stale.log" 2>&1 || status=$?
  [[ $status == 1 && $(start_report "$off") == "$report" && ! -e $root/starts ]] ||
    die 'ordinary start did not refuse the same stale receipt'

  # A stop requested while the fingerprint is being read cancels the
  # incident as well as preventing any late (failed) restore.
  stop_during_fingerprint=1
  restore_on restore-nonce
  unset stop_during_fingerprint
  [[ $restore_note == '; pool stays off (restore cancelled)' &&
    $(start_report "$off") == 'Receipt admission: cancelled'* &&
    ! -e $apply_marker && ! -e $root/starts ]] || die 'late receipt refusal resurrected a stopped restore'
  restore_on restore-nonce
  [[ $restore_note == '; pool stays off (restore cancelled)' ]] ||
    die 'a restore attempted after the stop did not report cancellation'
  printf 'holdid=restore-nonce\n' >"$apply_marker"
  hold_after_unlock=1 restore_on restore-nonce
  [[ $restore_note == '; pool stays off (restore cancelled)' && -s $hold ]] ||
    die 'a hold published immediately after restore admission was not cancellation'
  rm -f "$hold" "$apply_marker"

  # A newer switch can take the lease between the auto worker's initial
  # handoff and restore. Its earlier controller must not report stale.
  printf 'holdid=restore-nonce\nrecordid=old\n' >"$apply_marker"
  request=$'/nix/store/fixture-old\nold-request\nold'
  printf '%s\n' "$request" >"$auto_request"
  restore_on restore-nonce /nix/store/fixture-old "$request" old
  [[ $restore_note == '; pool stays off (restore cancelled)' &&
    $(start_report "$off") == 'Receipt admission: cancelled'* && ! -e $root/starts ]] ||
    die 'a superseded auto manager tried to restore under the new generation'
  rm -f "$apply_marker" "$auto_request"

  # A deliberate held stop supersedes a failure. A held retry does not
  # claim receipt failure or start slots.
  status=0
  turn_on >"$root/stale.log" 2>&1 || status=$?
  [[ $status == 1 && $(start_report "$off") == "$report" ]] || die 'start did not report receipt block'
  publish_hold
  cut_for_stop plain
  status=0
  turn_on >"$root/held.log" 2>&1 || status=$?
  [[ $status == 1 && -s $hold && ! -e $root/starts && $(start_report "$held") == 'Receipt admission: cancelled'* ]] ||
    die 'held stop was confused with receipt failure'
  rm "$hold"
  # Exercise the production enforcing fingerprint, not the policy stub used
  # by the transition scenarios above. Only host I/O is substituted.
  core_fixture() {
    local state=$root/core-state store_dir=$root/core-store
    local baseline status fixture_core core_unreadable part_failure
    mkdir -p "$state" "$store_dir"
    # shellcheck disable=SC1090
    source <(sed -n '/^fingerprint_input() {/,/^}/p' "$control")
    local runner_image=runner dind_image=dind engine_uid=42
    # shellcheck disable=SC2329 # Invoked by the production fingerprint.
    fingerprint_part() {
      [[ ${part_failure:-0} != 1 ]] || return 2
      printf '%s %064d\n' "$1" 1
    }
    # shellcheck disable=SC2329 # Invoked by the production fingerprint.
    read_core_pattern() {
      printf 'read\n' >>"$root/core-reads"
      [[ ${core_unreadable:-0} != 1 ]] || return 1
      printf '%s\n' "${fixture_core:-expected}"
    }
    baseline=$(fingerprint_input)
    printf '%s 2\n%s\n' "$(fingerprint_hash "$baseline")" "$baseline" >"$state/verified"
    : >"$root/core-reads"
    check_verification on "$(cut_seq)"
    [[ $(wc -l <"$root/core-reads") == 1 ]] || die 'matching admission read crash policy more than once'

    : >"$root/core-reads"
    fixture_core=changed
    status=0
    (check_verification on "$(cut_seq)") >"$root/core-stale.log" 2>&1 || status=$?
    [[ $status == 1 && $(<"$store_dir/start-blocked") == $'stale\ncore-pattern' &&
    $(wc -l <"$root/core-reads") == 1 ]] || die 'readable crash drift was not diagnosed from the enforcing read'
    status=0
    verify_fingerprint >/dev/null || status=$?
    [[ $status == 2 ]] || die 'the fingerprint wrapper lost the crash mismatch status'

    unset fixture_core
    core_unreadable=1
    : >"$root/core-reads"
    status=0
    (check_verification on "$(cut_seq)") >"$root/core-unreadable.log" 2>&1 || status=$?
    [[ $status == 1 && $(start_report "$off") == 'Receipt admission: unreadable'* &&
    $(wc -l <"$root/core-reads") == 1 ]] || die 'unreadable crash policy was not reported as unreadable'
    unset core_unreadable
    part_failure=1
    status=0
    (check_verification on "$(cut_seq)") >"$root/core-part-fail.log" 2>&1 || status=$?
    [[ $status == 1 && $(start_report "$off") == 'Receipt admission: unreadable'* ]] ||
      die 'another component exit 2 was mistaken for crash policy drift'
  }
  old_fingerprint=$(declare -f fingerprint_input)
  core_fixture
  eval "$old_fingerprint"

  # Unavailable evidence is not a mismatch. A matching live fingerprint
  # after that does not clear the incident at Type=exec acknowledgement.
  rm "$root/live-policy"
  status=0
  turn_on >"$root/unreadable.log" 2>&1 || status=$?
  [[ $status == 1 && $(start_report "$off") == 'Receipt admission: unreadable'* && ! -e $root/starts ]] ||
    die 'unreadable policy was confused with a stale receipt'
  printf '%s\n' "$fixture_policy" >"$root/live-policy"
  # A previous three-slot epoch was drained and a new two-slot start is
  # admitted. Its removed slot remains an incident until a runner registers.
  max_slots=3
  record_start_block stale 3 nat-routes
  rm -f "$state"/registration-*
  type_exec_race=1 start_race=0 turn_on >"$root/recovered.log" ||
    die "$(cat "$root/recovered.log" "$root/slot.log")"
  on='WSL burst on: 2 active slots; operator hold=no; configured slots=2'
  [[ $(<"$state/verified") == "$receipt" && $(<"$state/on") == 2 &&
  $(<"$root/starts") == $'slot@1\nslot@2' && $(<"$root/nft-state") == lift &&
  $(start_report "$on") == 'Receipt admission: stale'* && -e $store_dir/start-blocked-3 && ! -e $root/posted ]] ||
    die 'Type=exec acknowledgement hid the pre-registration refusal or minted a runner'

  slot_attempt 2
  [[ $(<"$store_dir/start-blocked-2") == $'stale\nnat-routes' && ! -e $root/posted ]] ||
    die 'the first slot admission did not record the refusal before minting'
  printf '%s\n' "$fixture_policy" >"$root/live-policy"
  slot_attempt 1
  [[ $(<"$root/runners") == 1 && $(start_report "$on") == 'Receipt admission: stale'* ]] ||
    die 'one slot registration erased another slot refusal'
  [[ ! -e $store_dir/start-blocked-3 && -e $store_dir/start-blocked-2 ]] ||
    die 'a registered runner did not retire only the out-of-range slot incident'
  slot_attempt 2
  [[ $(<"$root/runners") == $'1\n2' && $(start_report "$on") == 'Receipt admission: clear' ]] ||
    die 'both slots registered against the matching receipt, but the block is still open'
  # A slot's stale check that overlaps an explicit stop must not recreate
  # the incident, even if a stale on-toggle remains during teardown.
  printf '%s\n' "$changed_policy" >"$root/live-policy"
  rm -f "$state"/registration-*
  stop_during_fingerprint=1
  if slot_attempt 1; then die 'a cancelled slot refusal returned an error'; fi
  unset stop_during_fingerprint
  [[ $(start_report "$off") == 'Receipt admission: clear' && ! -e $store_dir/start-blocked-1 ]] ||
    die 'a slot refusal recreated an incident after the stop'

  # `on` while already ON (slot 2 stopped meanwhile) finishes the start with the saved count instead of asking for off.
  printf '%s\n' "$fixture_policy" >"$root/live-policy"
  printf '%s\n' 2 >"$state/on"
  rm -f "$hold" "$state/draining" "$runtime/apply-drain" "$root/starts" "$activation_inhibit"
  start_race=0 turn_on >"$root/again.log" 2>&1 || die "on while ON refused: $(cat "$root/again.log")"
  [[ $(<"$state/on") == 2 && $(<"$root/starts") == $'slot@1\nslot@2' && $(<"$root/again.log") == *'WSL burst on: 2 slots'* ]] ||
    die "on while ON did not restart the saved slots: $(cat "$root/again.log")"
  printf '%s\n' 'PASS: stale restore and both slot admissions fail closed; stop wins; only actual slot recovery clears a block'

  # Run the real verb dispatch against the same slots and firewall. A PTY
  # supplies terminal stdin as on WSL; SSH and unattended callers have none.
  # shellcheck disable=SC1090
  source <(sed -n '/^operator_console() {/,/^}/p;/^idle_off() {/,/^}/p;/^burst_status() {/,/^}/p' "$control")
  toggle() (
    # shellcheck disable=SC2034 # Read by the sourced controller and slot fixture.
    start_race=0
    # shellcheck disable=SC1090
    source <(sed -n '/^start_owner=manual$/,$p' "$control") "$@"
  )
  export WSL_CI_OPERATOR
  WSL_CI_OPERATOR=$(id -un)
  unset PKEXEC_UID
  PKEXEC_UID=$EUID toggle off </dev/ptmx
  [[ $(burst_status) == "$held" && $(<"$root/nft-state") == cut ]] || die 'operator console off did not hold and cut'
  before_hold=$(hold_id "$hold")
  for verb in on auto-on; do
    if toggle "$verb" </dev/null; then die "$verb remotely started a held pool"; fi
  done
  toggle off </dev/null
  if PKEXEC_UID=$((EUID + 1)) toggle on </dev/ptmx; then die 'a toggle account with a PTY released the hold'; fi
  write_marker off kept "$before_hold"
  if toggle on </dev/ptmx; then die 'console on overrode an apply drain'; fi
  rm "$apply_marker"
  printf '%s\n' "$request" >"$auto_request"
  if toggle on </dev/ptmx; then die 'console on overrode a pending post-apply attestation'; fi
  rm "$auto_request"
  (
    flock 3
    if toggle on </dev/ptmx; then die 'console on overrode a running attestation'; fi
  ) 3>>"$WSL_CI_ATTEST_LOCK"
  [[ $(hold_id "$hold") == "$before_hold" ]] || die 'a refused start or remote stop changed the operator hold'

  # Manual verification can satisfy a WAITING apply without --release-hold.
  # Publish a receipt using the real completion path, retaining the exact hold.
  manual_pass() (
    # shellcheck disable=SC2034 # Read by the sourced controller.
    local max_slots=2 WSL_CI_ATTEST_REQUEST=$1
    unset INVOCATION_ID
    cp "$state/verified" "$state/verified.pending"
    attest_finish "$generation" "$2" no
  )
  old_request=$generation$'\nfirst\nfirst-record'
  next_request=$generation$'\nsecond\nsecond-record'
  replace_hold "$hold"
  next_hold=$(hold_id "$hold")
  write_marker off kept "$next_hold" second-record
  printf '%s\n' "$next_request" >"$auto_request"
  touch "$auto_wake"
  manual_pass "$old_request" "$before_hold"
  [[ $(<"$auto_request") == "$next_request" && -e $auto_wake && $(auto_record_id) == second-record &&
  $(hold_id "$hold") == "$next_hold" ]] || die 'a manual pass consumed a successor request, record or hold'
  # A successor drain can precede its activation and keep the same hold.
  write_marker off kept "$next_hold" third-record
  manual_pass "$next_request" "$next_hold"
  [[ $(auto_record_id) == third-record && $(hold_id "$hold") == "$next_hold" ]] ||
    die 'manual completion retired a successor drain'
  waiting=$generation$'\nthird\nthird-record'
  printf '%s\n' "$waiting" >"$auto_request"
  record_result "$auto_waiting" >/dev/null
  manual_pass "$waiting" "$next_hold"
  [[ ! -e $auto_request && ! -e $apply_marker && $(hold_id "$hold") == "$next_hold" && $(burst_status) == "$held" ]] ||
    die 'manual pass left a waiting restore intent or released the operator hold'
  PKEXEC_UID=$EUID toggle on </dev/ptmx
  [[ ! -e $hold && -f $state/on && $(<"$root/nft-state") == lift ]] || die 'operator console on did not release and start'
  toggle off </dev/null
  [[ $(burst_status) == "$off" ]] || die 'remote off left a hold'
  PKEXEC_UID=$((EUID + 1)) toggle off </dev/ptmx
  [[ $(burst_status) == "$off" ]] || die 'a toggle account with a PTY set a hold'
  toggle auto-on </dev/null
  toggle idle-off </dev/null
  [[ $(burst_status) == "$off" ]] || die 'idle stop left a hold or did not stop'
  toggle off </dev/ptmx
  [[ $(burst_status) == "$held" ]] || die 'sudo console off did not hold an already idle pool'
  before_hold=$(hold_id "$hold")
  toggle off --hold </dev/ptmx
  [[ -f $hold && $(hold_id "$hold") != "$before_hold" ]] || die 'legacy console off did not reassert the hold'
  toggle on </dev/ptmx
  [[ ! -e $hold && -f $state/on ]] || die 'sudo console on did not release and start'

  # Freeze a console stop after the cut and give the competing start the
  # uncontended control lock. The new cut sequence alone cannot reject it.
  mkfifo "$root/stop-ready" "$root/stop-resume"
  exec {stop_ready}<>"$root/stop-ready" {stop_resume}<>"$root/stop-resume"
  pause_stop=1 toggle off </dev/ptmx >"$root/paused-stop" &
  stopper=$!
  read -r -t 15 _ <&"$stop_ready" || die 'stop did not reach control admission'
  [[ -f $state/on && -s $hold && $(<"$root/nft-state") == cut ]] || die 'stop waited for control before cutting'
  before_hold=$(hold_id "$hold")
  if toggle on </dev/ptmx; then die 'console on lifted the cut of an unfinished stop'; fi
  if toggle release </dev/ptmx; then die 'release erased the hold of an unfinished stop'; fi
  printf 'resume\n' >&"$stop_resume"
  wait "$stopper"
  exec {stop_ready}>&- {stop_resume}>&-
  [[ $(burst_status) == "$held" && $(hold_id "$hold") == "$before_hold" && $(<"$root/nft-state") == cut ]] ||
    die 'overlapping start left the stopped pool unheld or lifted'
  toggle on </dev/ptmx
  [[ ! -e $hold && -f $state/on && $(<"$root/nft-state") == lift ]] || die 'completed stop still blocked console on'
  printf '%s\n' 'PASS: an unfinished console stop fences release until teardown; a manual pass retires only its own waiting restore'
  printf '%s\n' 'PASS: console off holds until console on; remote off and idle-off leave the pool unheld'

  # A marker that cannot be created must not turn a stop into a false success.
  if hold=$root/missing/operator-hold toggle off </dev/ptmx >"$root/hold-failure" 2>&1; then
    die 'console off succeeded without saving the hold'
  fi
  [[ $(burst_status) == "$off" && $(<"$root/nft-state") == cut &&
  $(<"$root/hold-failure") == *'could not save the operator hold'* &&
  $(<"$root/hold-failure") != *'Operator hold set'* ]] || die 'a failed hold was hidden or prevented the stop'
  toggle on </dev/ptmx
  [[ -f $state/on ]] || die 'a failed hold write left a stale stop fence'
)

# 9. Stop-command success is not a storage or cgroup receipt. Units in this
# fixture always report inactive; resource evidence survives independently.
# shellcheck source=modules/nixos/myparcelle-ci-wsl-slots.sh
source "$4"
# shellcheck source=modules/nixos/myparcelle-ci-wsl-slot-report.sh
source "$5"
# shellcheck disable=SC1090
source <(sed -n '/^control_lock() {/,/^}/p;/^exclude_activation() {/,/^}/p;/^turn_off() {/,/^}/p;/^turn_off_locked() {/,/^}/p;/^stop_slots_locally() {/,/^}/p;/^attest_preflight() {/,/^}/p' "$control")
rm -f -- "$state"/registration-*
store=$store_dir/jobs.img
activation_lease=$root/activation-lease
touch "$store" "$activation_lease"
# shellcheck disable=SC2034 # Read by the sourced controller.
activation_inhibit=$runtime/inhibit
# shellcheck disable=SC2329
open_state() { :; }
# shellcheck disable=SC2329
slot_report() { printf 'DIAG slot %s\n' "$1" >&2; }
# shellcheck disable=SC2329
systemctl() {
  case "$1:$2" in
    stop:*) return 0 ;;
    show:-p)
      case "$3" in
        ActiveState) echo inactive ;;
        ControlGroup) echo ;;
        *) return 2 ;;
      esac
      ;;
    *) return 2 ;;
  esac
}
storage=device_fixture
# shellcheck disable=SC2329 # Invoked via "$storage".
device_fixture() {
  local device=$root/device-$2
  case "$1" in
    inspect)
      [[ ${fault:-} != "inspect-$2" ]] || return 1
      if [[ $2 == template && ${mount_rc:-32} != 32 ]]; then
        [[ $mount_rc == 0 ]] || return 1
        echo residue
        return
      fi
      if [[ -f $device ]]; then echo residue; else echo clean; fi
      ;;
    stop)
      [[ ${fault:-} != "stop-$2" ]] || return 1
      if [[ $2 == template && ${mount_rc:-32} == 0 ]]; then
        [[ ${fixture_holder:-gone} == gone ]] || return 1
        mount_rc=32
      fi
      if [[ ${fault:-} != "pinned-$2" ]]; then rm -f -- "$device"; fi
      ;;
    *) return 2 ;;
  esac
}
# The receipt's exit codes distinguish live descendants from unknown state.
# shellcheck disable=SC2034 # Read by engine_teardown.
WSL_CI_ENGINE_STOP=$root/receipt.py
cat >"$WSL_CI_ENGINE_STOP" <<'PY'
import os, sys
slot = sys.argv[1].split("@")[1].removesuffix(".service")
sys.exit(int(os.environ.get("RECEIPT_" + slot, "0")))
PY
# shellcheck disable=SC2034 # Read by the sourced turn_off and attest_preflight.
max_slots=1
for fault in inspect-1 stop-1 pinned-1 inspect-template stop-template pinned-template; do
  touch "$root/device-1" "$root/device-template" "$store_dir/template.next"
  if (turn_off) >"$root/last" 2>&1; then die "$fault allowed off"; fi
  [[ -f $state/draining && -f $activation_inhibit && -f $store_dir/template.next ]] ||
    die "$fault cleared a drain interlock or unlinked staging"
  ! grep -Fxq 'Slots stopped.' "$root/last" || die "$fault reported successful teardown"
done
unset fault
rm "$store_dir/template.next" # orphaned loop still pins an unlinked inode
touch "$root/device-1" "$root/device-template"
(turn_off) >"$root/last" 2>&1 || die 'off could not reclaim devices of inactive units'
[[ ! -e $root/device-1 && ! -e $root/device-template && ! -e $activation_inhibit && ! -e $state/draining ]] ||
  die 'off ignored orphaned devices or kept a proven drain interlocked'
echo 'PASS: off reclaims devices of inactive units, including a builder without a staging pathname; failed observation or cleanup keeps the drain interlocked'

touch "$store_dir/template.next"
mkdir -p "$runtime/engine-template" "$store_dir/engine-template"
python3 -c 'import os, socket, sys; os.chdir(sys.argv[1]); socket.socket(socket.AF_UNIX).bind("docker.sock")' "$runtime/engine-template"
if (turn_off) >"$root/last" 2>&1; then die 'off ignored the surviving builder socket'; fi
[[ -f $store_dir/template.next && -f $state/draining && -f $activation_inhibit ]] || die 'builder socket did not preserve staging and drain'
rm -f -- "$runtime/engine-template/docker.sock"
fixture_holder=busy
for mount_rc in 0 1; do
  if (turn_off) >"$root/last" 2>&1; then die "off accepted builder mount result $mount_rc"; fi
  [[ -f $store_dir/template.next && -f $activation_inhibit ]] || die 'builder mount observation did not preserve staging and drain'
done
mount_rc=0
fixture_holder=gone
for receipt in 1 2; do
  if (
    export RECEIPT_template=$receipt
    turn_off
  ) >"$root/last" 2>&1; then die "off accepted builder cgroup result $receipt"; fi
  [[ -f $store_dir/template.next && -f $activation_inhibit ]] || die 'builder cgroup observation did not preserve staging and drain'
done
(turn_off) >"$root/last" 2>&1 || die 'clean builder not discarded'
[[ ! -e $store_dir/template.next && ! -e $activation_inhibit ]] || die 'proven builder kept staging or drain'
echo 'PASS: only a confirmed builder cgroup, socket, mount and storage teardown permits unlink and drain release'

touch "$root/device-1"
if (attest_preflight) >"$root/last" 2>&1; then die 'preflight accepted an unowned slot device'; fi
[[ -e $root/device-1 ]] || die 'preflight touched an unowned slot device'
touch "$state/attest-owned-1" "$root/device-template"
fault=pinned-1
if (attest_preflight) >"$root/last" 2>&1; then die 'preflight accepted a surviving owned slot device'; fi
[[ -e $state/attest-owned-1 ]] || die 'preflight dropped the pinned slot ownership marker'
unset fault
(attest_preflight) >"$root/last" 2>&1 || die 'preflight could not clean interrupted attestation'
[[ ! -e $root/device-1 && ! -e $root/device-template && ! -e $state/attest-owned-1 ]] ||
  die 'preflight left an owned slot or unlinked builder device'
echo 'PASS: attestation refuses unowned slot devices, retains unproven ownership and recovers owned and orphaned builder devices'
