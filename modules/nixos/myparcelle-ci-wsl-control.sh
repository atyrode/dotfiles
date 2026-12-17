# Trusted host control plane; this script is never mounted in a worker.
# shellcheck shell=bash
prefix=$1
max_slots=$2
slot_disk_gib=$3
runner_image=$4
dind_image=$5
registrar_key=$6
probe=$7
canary=$8
ci_public_ipv4=$9
dev_public_ipv4=${10}
storage=${11}
engine_uid=${12}
subid_start=${13}
subid_end=${14}
core_pattern=${15}
shift 15
# The PC's runners are tyrode-dev organisation runners in the PC's own runner group, open to myParcelle alone: plain
# runners of the shared pool, taking what ci-01, ci-02 and ci-03 take. The PC holds no GitHub
# credential: dev-01 registers them (the agents' App broker's `pc-pool` socket, which reads the group back before each
# registration and chooses its group and labels), reached by `registrar` through one forced SSH command.
runtime=/run/$prefix
store_dir=/var/lib/$prefix
store=$store_dir/jobs.img
state=$store_dir/control
hold=$store_dir/operator-hold
images_root=$store_dir/images
warm_root=$store_dir/warm
activation_lease=/run/atyrode-wsl-ci-activation.lock
activation_inhibit=/run/atyrode-wsl-ci-enabled
control_kib=$((64 * 1024))
reserve_kib=$((15 * 1024 * 1024))
gib_kib=$((1024 * 1024))
slot_kib=$((slot_disk_gib * 1024 * 1024))

fail() {
  printf 'ci-burst: %s\n' "$*" >&2
  exit 1
}
((EUID == 0)) || fail 'run with sudo'
umask 077
# shellcheck source=modules/nixos/myparcelle-ci-wsl-hold.sh
source "$WSL_CI_HOLD_LIB"
# shellcheck source=modules/nixos/myparcelle-ci-wsl-slot-report.sh
source "$WSL_CI_SLOT_REPORT"
# shellcheck source=modules/nixos/myparcelle-ci-wsl-counts.sh
source "$WSL_CI_COUNTS"
# shellcheck source=modules/nixos/myparcelle-ci-wsl-slots.sh
source "$WSL_CI_SLOTS"
# shellcheck source=modules/nixos/myparcelle-ci-wsl-report.sh
source "$WSL_CI_REPORT"
# shellcheck source=modules/nixos/myparcelle-ci-wsl-auto.sh
source "$WSL_CI_AUTO"
if [[ ${1:-} != status ]]; then
  install -d -m 0700 "$runtime" "$store_dir" "$runtime/docker-client"
fi
export DOCKER_CONFIG="$runtime/docker-client"

open_state() {
  [[ -f $store ]] || fail 'run the local verifier to prepare the fixed-size store first'
  systemctl start "$prefix-store.service"
  mountpoint --quiet "$state" || fail 'fixed-size control filesystem is not mounted'
}

# The policy table without what traffic changes: the dynamic per-destination
# deny sets' elements, counter values and kernel handles.
egress_policy() {
  nft -j -s -nn list table inet myparcelle_ci_wsl | jq -cS '
    .nftables |= map(select(has("metainfo") | not)
      | select((has("rule") and (.rule.chain == "cut_out" or .rule.chain == "cut_in")) | not)
      | if has("counter") then del(.counter.packets, .counter.bytes)
        elif has("set") and (.set.name == "denied4" or .set.name == "denied6") then del(.set.elem, .set.count)
        else . end)
    | walk(if type == "object" then del(.handle) else . end)'
}

# Hash the full output of each named component, including interior and
# trailing newlines, so a failed read cannot produce a partial receipt.
fingerprint_part() {
  local name=$1 hash
  shift
  hash=$("$@" | sha256sum) || return 1
  printf '%s %s\n' "$name" "${hash%% *}"
}

fingerprint_tools() {
  sha256sum "$0" "$probe" "$WSL_CI_COUNTS" "$WSL_CI_PROCESSES" "$WSL_CI_SLOTS" "$WSL_CI_AUTO" "$WSL_CI_REPORT" "$WSL_CI_IMAGES" \
    "$WSL_CI_SKOPEO_POLICY" "$WSL_CI_ATTEST" "$WSL_CI_TOGGLE_ON" "$WSL_CI_TOGGLE_OFF" "$WSL_CI_TOGGLE_STATUS" \
    "$WSL_CI_TOGGLE_AUTO_ON" "$WSL_CI_TOGGLE_IDLE_OFF" "$WSL_CI_TOGGLE_EPOCH" "$WSL_CI_TOGGLE_BUTTON_ON" \
    "$WSL_CI_TOGGLE_BUTTON_OFF"
}

fingerprint_units() {
  local slot
  systemctl cat "$(engine_unit template)" || return 1
  for ((slot = 1; slot <= max_slots; slot++)); do
    systemctl cat "$(engine_unit "$slot")" "$(slice_unit "$slot")" || return 1
  done
}

fingerprint_rules() {
  # Ignore only UID ranges which cannot match the worker.
  ip -j -4 rule show | jq -c --argjson uid "$engine_uid" '
    [.[] | select(has("not") or .uid_start == null or .uid_end == null or (.uid_start <= $uid and $uid <= .uid_end))]
  '
}

# The interface that carries the route to the probe: eth0 under NAT, and
# whatever the host's network gives the guest under mirrored networking.
uplink_dev() {
  ip -j -4 route get "$WSL_CI_NAT_PROBE" | jq -er '.[0].dev'
}

fingerprint_nat() {
  local uplink
  uplink=$(uplink_dev) || return 1
  ip -j -4 route show table all dev "$uplink" | jq -c '[.[] | {dst, gateway, prefsrc}] | sort_by(.dst, .gateway, .prefsrc)'
}

# Mirrored: the boot-time inbound table, without counters, so that its rules (and only they)
# are part of the receipt.
inbound_guard_policy() {
  if [[ $WSL_CI_NETWORKING_MODE != mirrored ]]; then
    printf 'none\n'
    return
  fi
  nft -j list table inet myparcelle_ci_wsl_inbound | jq -cS '
    .nftables |= map(select(has("metainfo") | not))
    | walk(if type == "object" then del(.handle) else . end)'
}

read_core_pattern() {
  cat /proc/sys/kernel/core_pattern
}

fingerprint_input() {
  local actual_core
  actual_core=$(read_core_pattern) || return 1
  [[ $actual_core == "$core_pattern" ]] || return 2
  # Reserve status 2 for the successful read above: commands below may
  # themselves exit 2, but any such failure means unreadable evidence.
  if fingerprint_part images printf '%s\n' "$runner_image" "$dind_image" &&
    fingerprint_part kernel uname -r &&
    fingerprint_part tools fingerprint_tools &&
    fingerprint_part authorization sha256sum /etc/polkit-1/rules.d/10-nixos.rules \
      /run/current-system/sw/share/polkit-1/actions/org.atyrode.ci-burst.policy &&
    fingerprint_part units fingerprint_units &&
    fingerprint_part egress egress_policy &&
    fingerprint_part worker-routes ip -j -4 route show table "$engine_uid" &&
    fingerprint_part policy-routing fingerprint_rules &&
    fingerprint_part core-pattern printf '%s\n' "$core_pattern" &&
    fingerprint_part nat-routes fingerprint_nat &&
    fingerprint_part inbound-guard inbound_guard_policy &&
    # IPv6 is dropped independently of its routing table; the temporary
    # IPv6 canary routes must not invalidate a pass.
    fingerprint_part networking-mode /bin/wslinfo --networking-mode; then
    return 0
  fi
  return 1
}

fingerprint_hash() {
  printf '%s\n' "$1" | sha256sum | cut -d ' ' -f 1
}

# Diagnostic only: a legacy receipt has no named baseline. Bind the baseline
# to the saved hash before using it, and emit only names from the live schema.
fingerprint_changes() {
  local baseline=$1 actual=$2 name hash before
  # Never persist arbitrary fingerprint input, even if a future component
  # accidentally emits additional fields.
  while IFS=' ' read -r name hash; do
    [[ $name =~ ^(images|kernel|tools|authorization|units|egress|worker-routes|policy-routing|core-pattern|nat-routes|networking-mode|inbound-guard)$ &&
      $hash =~ ^[0-9a-f]{64}$ ]] || continue
    before=$(awk -v component="$name" '$1 == component { print $2; exit }' <<<"$baseline")
    [[ $before == "$hash" ]] || printf '%s\n' "$name"
  done <<<"$actual"
}

verify_fingerprint() {
  local input
  input=$(fingerprint_input) || return "$?"
  fingerprint_hash "$input"
}

verification_refused() {
  local reason=$1 message=$2 mode=${3:-} seq=${4:-} nonce=${5:-} differences=${6:-}
  # Only an attempted start opens an incident. A racing stop or hold
  # retires the attempt; a slot must also still belong to the live pool.
  if [[ -n $mode ]]; then
    hold_lock
    if [[ $(cut_seq) != "$seq" || -f $hold ]] ||
      { [[ $mode == restore ]] && ! restore_authorized "$nonce" "${restore_generation:-}" "${restore_request:-}" "${restore_record:-}"; } ||
      [[ $mode == slot && (! -f $state/on || -f $state/draining || ! -f $runtime/lifted) ]]; then
      hold_unlock
      if [[ $mode == restore ]]; then exit 3; fi
      if [[ $mode == slot ]]; then exit 0; fi
    else
      local slot=
      [[ $mode != slot ]] || slot=$nonce
      record_start_block "$reason" "$slot" "$differences" ||
        printf 'ci-burst: could not record the receipt block\n' >&2
      hold_unlock
    fi
  fi
  fail "$message"
}

check_verification() {
  local live actual saved baseline differences='' fingerprint_status=0
  local mode=${1:-} seq=${2:-} owner=${3:-}
  [[ -s $state/verified ]] ||
    verification_refused missing 'run the local isolation verifier first' "$mode" "$seq" "$owner"
  if ! read -r saved verified_slots <"$state/verified" ||
    [[ ! $saved =~ ^[0-9a-f]{64}$ || ! $verified_slots =~ ^[1-4]$ ]] || ((verified_slots > max_slots)); then
    verification_refused invalid 'invalid isolation verification receipt; run the local isolation verifier first' "$mode" "$seq" "$owner"
  fi
  systemctl start "$prefix-egress.service" ||
    verification_refused unreadable 'could not read live isolation policy' "$mode" "$seq" "$owner"
  live=$(fingerprint_input) || fingerprint_status=$?
  case $fingerprint_status in
    0) ;;
    2) verification_refused stale 'isolation verification is stale (crash policy changed)' "$mode" "$seq" "$owner" core-pattern ;;
    *) verification_refused unreadable 'could not read live isolation policy' "$mode" "$seq" "$owner" ;;
  esac
  actual=$(fingerprint_hash "$live") ||
    verification_refused unreadable 'could not read live isolation policy' "$mode" "$seq" "$owner"
  if [[ $actual != "$saved" ]]; then
    if [[ -n $mode ]]; then
      baseline=$(tail -n +2 "$state/verified") || baseline=
      if [[ -n $baseline && $(fingerprint_hash "$baseline") == "$saved" ]]; then
        differences=$(fingerprint_changes "$baseline" "$live") || differences=
      fi
    fi
    verification_refused stale 'isolation verification is stale' "$mode" "$seq" "$owner" "$differences"
  fi
}

check_slot() {
  [[ $1 =~ ^[1-4]$ ]] || fail 'invalid slot'
  (($1 <= max_slots)) || fail 'invalid slot'
}
attest_preflight() {
  local slot residue marker
  for ((slot = 1; slot <= max_slots; slot++)); do
    marker=$state/attest-owned-$slot
    [[ ! -e $state/registration-$slot && ! -e $state/registration-$slot-deferred ]] ||
      fail "slot $slot still has a runner registration; drain before attesting"
    if slot_residue "$slot"; then
      slot_report "$slot" >&2
      [[ -f $marker && $(systemctl show -p ActiveState --value "$(slot_unit "$slot")") == inactive ]] ||
        fail "unexpected slot $slot resources; refusing to stop a slot not owned by attestation"
      printf 'HOST: cleaning interrupted attestation resources in slot %d\n' "$slot" >&2
      stop_engine "$slot" || fail "could not stop interrupted slot $slot"
      finish_engine_stop "$slot"
      verify_slot_clean "$slot"
    else
      residue=$?
      ((residue == 1)) || fail "cannot inspect slot $slot residue"
    fi
    rm -f -- "$marker"
  done
  discard_staging
  printf '%s\n' 'PASS: no leftover slot or builder units, cgroups, mounts, Docker sockets or snapshot devices' >&2
}

# One operation of dev-01's PC registrar, as the registrar UID with its own SSH key, over fleet WireGuard:
#   mint NAME     the JIT registration of runner NAME: {"runner":{"id":ID},"encoded_jit_config":...}
#   find NAME     the pool group's runners named NAME: {"total_count":N,"runners":[...]}
#   list          every runner of the pool group, the same shape
#   delete ID     remove that runner of the pool group: prints GitHub's HTTP status (404: no such PC runner)
#   drain ID      label that runner of the pool group `wsl-ci-draining`: prints GitHub's HTTP status
# A failed answer (no connection, a refusal, GitHub unreachable) fails. ssh's own
# message still reaches stderr; exit 75 replaces ssh's 255 only when that message
# names a connection that could not be made or kept (registrar_transport_lost).
# A fleet tunnel that has been quiet holds the first packet until WireGuard's handshake completes: one initiation
# every 5 s (REKEY_TIMEOUT) plus jitter, so a connect needs well over 5 s. ConnectTimeout is 20 s, and a caller that
# must reach dev-01 (attestation, slot start) bounds the whole request at 40 s through request_max_time; a status
# read keeps its short bound and reports "unknown" instead of waiting.
registrar() {
  [[ -s $registrar_key ]] || fail 'the PC registrar key is not placed'
  local errors rc=0
  local -a as_registrar=()
  [[ -z ${WSL_CI_REG_UID:-} ]] || as_registrar=(setpriv --reuid="$WSL_CI_REG_UID" --regid="$WSL_CI_REG_UID" --clear-groups --)
  # stdout stays the caller's (fd 3); stderr is read here, then passed on.
  {
    errors=$(timeout "${request_max_time:-30}" "${as_registrar[@]}" ssh -F /dev/null -6 -T -i "$registrar_key" \
      -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null \
      -o UserKnownHostsFile="$WSL_CI_REGISTRAR_KNOWN_HOSTS" -o ConnectTimeout=20 -o ClearAllForwardings=yes \
      "wsl-pc-registrar@$WSL_CI_REGISTRAR_HOST" "$@" </dev/null 2>&1 1>&3 3>&-) || rc=$?
  } 3>&1
  [[ -z $errors ]] || printf '%s\n' "$errors" >&2
  if ((rc == 255)) && registrar_transport_lost "$errors"; then rc=75; fi
  observe_registrar "${1:-}" "$rc" >/dev/null 2>&1 || :
  return "$rc"
}
# Whether ssh's messages name a connection that could not be made or kept, and no
# authentication or host key refusal: only that is a transient transport failure.
registrar_transport_lost() {
  case $1 in
    *'Host key verification failed'* | *'IDENTIFICATION HAS CHANGED'* | *'host key'* | *'Permission denied'* | *'Too many authentication failures'*) return 1 ;;
  esac
  case $1 in
    *'Connection timed out'* | *'timed out during banner exchange'* | *'No route to host'* | *'Network is unreachable'* | \
      *'Connection refused'* | *'Connection reset by peer'* | *'kex_exchange_identification: Connection closed by remote host'*) return 0 ;;
  esac
  return 1
}

# Commands which mutate GitHub runner registrations are serialized with off.
# File descriptors holding the locks are closed before the untrusted job runs.
slot_lock() {
  exec 8>"$runtime/registrations"
  flock 8
}
slot_unlock() {
  flock -u 8
  exec 8>&-
}
# The operator hold is published and compared-and-removed under one SHORT lock
# that is never held across network I/O (the registration lock can be).
hold_lock() {
  exec 5>"$runtime/hold"
  flock 5
}
hold_unlock() {
  flock -u 5
  exec 5>&-
}
# The pool's packet cutoff: one atomic nft transaction, no network. EVERY cut
# transition runs under the hold lock, and the egress service takes the same lock
# to replace the table with the cut state inside its own transaction, so no
# transition can be undone by another. "lifted" exists only while lifted; the
# pool is cut by default (boot, a replaced table). cut-seq counts cuts: a start
# lifts only if no stop was requested since it began.
cut_seq() {
  local seq=0
  [[ ! -s $runtime/cut-seq ]] || seq=$(<"$runtime/cut-seq")
  printf '%s\n' "$seq"
}
# With the hold lock held: cut, count it.
cut_locked() {
  local seq status=0
  rm -f -- "$runtime/lifted"
  seq=$(cut_seq)
  printf '%s\n' "$((seq + 1))" >"$runtime/cut-seq" || status=1
  # The cut file creates the table and chains if they are absent: a stop never
  # depends on the egress unit having run.
  nft -f "$WSL_CI_CUT_RULES" || status=1
  return "$status"
}
cut_pool() {
  local status=0
  hold_lock || return 1
  cut_locked || status=1
  hold_unlock
  return "$status"
}
# Cut only while OWNER still owns the lift (the lifted mark carries its token):
# a start that lifted since is never cut by an exit trap of the attestation.
cut_pool_if_owned() {
  local status=0
  hold_lock || return 1
  if [[ -e $runtime/lifted && $(<"$runtime/lifted") == "$1" ]]; then cut_locked || status=1; fi
  hold_unlock
  return "$status"
}
# Usage: lift_cut SEQ HOLD_ID [OWNER]: lifts only if no cut happened since SEQ was
# read (at admission) and the hold still is HOLD_ID ("absent" for a start), both
# checked under the same lock as the lift.
lift_cut() {
  hold_lock || return 1
  if [[ $(cut_seq) != "$1" || $(hold_id "$hold") != "$2" ]]; then
    hold_unlock
    return 1
  fi
  printf '%s\n' "${3:-on}" >"$runtime/lifted"
  nft -f "$WSL_CI_LIFT_RULES" || {
    rm -f -- "$runtime/lifted"
    hold_unlock
    return 1
  }
  hold_unlock
}
# A killed attestation can leave the cut lifted with the pool off: the next
# control command that finds it idle restores it.
# An attestation holds its lock for its whole run.
attest_idle() {
  local idle=1
  exec 4>>"${WSL_CI_ATTEST_LOCK:-/run/wsl-ci-attest.lock}"
  if flock -n 4; then
    idle=0
    flock -u 4
  fi
  exec 4>&-
  return "$idle"
}
recut_if_idle() {
  [[ -e $runtime/lifted && ! -f $state/on && ! -e $runtime/apply-drain ]] || return 0
  # Lock order: the attestation lock, then the hold lock (the attestation itself
  # holds the former for its whole run). The attestation lock stays held through
  # the decision and the cut, so no attestation can begin in between.
  exec 4>>"${WSL_CI_ATTEST_LOCK:-/run/wsl-ci-attest.lock}"
  if ! flock -n 4; then
    exec 4>&-
    return 0
  fi
  if hold_lock; then
    # Re-checked under both locks: a start that began meanwhile has written its mark.
    if [[ -e $runtime/lifted && ! -f $state/on && ! -e $runtime/apply-drain ]]; then cut_locked || :; fi
    hold_unlock
  fi
  flock -u 4
  exec 4>&-
  return 0
}
# The firewall's actual state: 0 = the cutoff is in force, 1 = lifted, 2 = unreadable.
cut_in_force() {
  local out
  out=$(nft -j list chain inet myparcelle_ci_wsl cut_out 2>/dev/null) || return 2
  jq -e '[.nftables[].rule? | select(. != null)] | length > 0' <<<"$out" >/dev/null
}
# Status invariant: what the pool is reported as and what the firewall does must agree.
cut_mismatch_report() {
  local rc=0
  cut_in_force || rc=$?
  ((rc != 2)) || return 0
  if [[ $1 == 'WSL burst on:'* && $rc == 0 ]]; then
    printf '%s\n' 'WARNING: the pool is reported ON but its packet cutoff is in force, so its slots cannot reach the network. Run: sudo ci-burst off, then sudo ci-burst on.'
  elif [[ $1 == 'WSL burst off'* && $rc == 1 ]] && attest_idle; then
    printf '%s\n' 'WARNING: the pool is OFF but its packet cutoff is lifted (an attestation was interrupted). Run sudo ci-burst off to restore it.'
  fi
}
# Registrations still on record are removed under the ceilings (the registrar
# UID), bounded, before an attestation inspects them. Exit 75 only when dev-01's
# PC registrar could not be reached: GitHub's state is then unknown, the record is
# kept, and the same attestation may simply be retried.
reconcile_registrations() {
  # Runs with the registration lock already held by the caller (attest-reserve).
  local slot rc
  request_max_time=40
  for ((slot = 1; slot <= max_slots; slot++)); do
    rc=0
    forget "$slot" deferred || rc=$?
    ((rc != 0)) || forget "$slot" || rc=$?
    case $rc in
      0) ;;
      2) fail "slot $slot: GitHub still shows its previous runner offline but assigned to a job; it is never removed while assigned; retry the attestation once GitHub has ended that job" ;;
      3)
        printf 'ci-burst: %s\n' "slot $slot: dev-01's PC registrar could not be reached, so the previous runner registration's GitHub state is unknown; its record is kept; retry the attestation once dev-01 is reachable" >&2
        exit 75
        ;;
      *) fail "slot $slot still has a runner registration that could not be removed (cause above); retry the attestation" ;;
    esac
  done
}
publish_hold() {
  local status=0
  hold_lock || return 1
  if ! replace_hold "$hold" || ! sync "$store_dir"; then status=1; fi
  hold_unlock
  return "$status"
}
# Usage: release_hold_if_unchanged ID: remove the hold only if it still is ID.
release_hold_if_unchanged() {
  local removed=no
  hold_lock || return 1
  if [[ $(hold_id "$hold") == "$1" ]] && rm -f -- "$hold" && sync "$store_dir"; then
    removed=yes
  fi
  hold_unlock
  [[ $removed == yes ]]
}

control_lock() {
  exec 9>"$runtime/control"
  if [[ ${1:-} == wait ]]; then
    flock 9
  else
    flock -n 9 || fail 'another toggle/verification is running'
  fi
}
control_unlock() {
  flock -u 9
  exec 9>&-
}

record_registration() {
  local slot=$1 name=$2 id=${3:-} next
  next=$(mktemp "$state/.registration.XXXXXX")
  printf '%s\n%s\n' "$name" "$id" >"$next"
  sync "$next"
  mv -T "$next" "$state/registration-$slot"
  sync "$state"
}

# `registrar` exit statuses that mean no complete answer came back from dev-01 for
# a reason other than a refusal: 124, the local bound; 75, a connection ssh could
# not make or keep. A bare 255 (which also covers a host key or key refusal), the
# forced command's refusals and the broker's HTTP errors are not among them.
registrar_unreached() {
  (($1 == 124 || $1 == 75))
}

# Only the empty file's name and mtime matter. Never wait for another writer;
# a missing sample is preferable to delaying registration. An answer is not API success.
observe_registrar() {
  case $1 in
    find | mint | delete | drain | list) ;;
    *) return 0 ;;
  esac
  [[ -d ${state:-} && -O $state && ! -L $state ]] || return 1
  local dir=$state/registrar-status outcome=failed
  if (($2 == 0)); then
    outcome=answered
  elif registrar_unreached "$2"; then
    outcome=unreachable
  fi
  [[ -d $dir && -O $dir && ! -L $dir ]] || mkdir -m 0700 -- "$dir" || return 1
  {
    flock -n 3 &&
      rm -f -- "$dir"/{find,mint,delete,drain,list}-{answered,unreachable,failed} &&
      install -T -m 0600 /dev/null "$dir/$1-$outcome"
  } 3<"$dir"
}

# 0 and the entry (or "absent"); 3 when dev-01 could not be reached; 1 otherwise.
find_registration() {
  local name=$1 reply rc=0
  [[ $name =~ ^wsl-merge-[1-4]-[a-f0-9-]{36}$ ]] || fail 'invalid stored registration name'
  # A lookup that did not complete (a timeout, even one after valid JSON began
  # to arrive, an HTTP error, a body that is not the complete reply) is a
  # FAILURE, never "absent": the caller keeps its record. The status is checked
  # here, because a call site under `||` or `!` turns errexit off.
  reply=$(registrar find "$name") || rc=$?
  if ((rc != 0)); then
    registrar_unreached "$rc" && return 3
    return 1
  fi
  jq -cse --arg name "$name" '
      select(length == 1) | .[0]
      | select((.runners | type == "array") and .total_count == (.runners | length)
          and all(.runners[]; (.name | type == "string" and length > 0)))
      | [.runners[] | select(.name == $name)]
      | if length == 0 then "absent" elif length == 1 then .[0] else empty end
    ' <<<"$reply" 2>/dev/null
}

wait_runner() {
  local slot=$1 engine
  # A CLI transport failure does not prove the container stopped. Leave the
  # engine running and retry locally rather than interrupting a live job.
  until slot_docker "$slot" wait runner; do
    engine=$(systemctl show -p ActiveState --value "$(engine_unit "$slot")") || engine=unknown
    case "$engine" in
      inactive) return 0 ;;
      active) ;;
    esac
    sleep 5
  done
}

run_slot() {
  local slot=$1 count body response encoded id name verified_slots seq retired request_max_time=40
  check_slot "$slot"
  seq=$(cut_seq)
  [[ -f $state/on && ! -f $state/draining && ! -f $hold ]] || return 0
  [[ -f $activation_inhibit ]] || fail 'WSL apply interlock is not active'
  count=$(pool_slots) || fail 'missing configured slot count'
  ((slot <= count)) || fail 'slot is not part of this burst'
  check_disk_reserve "$count"
  check_verification slot "$seq" "$slot"
  ((count <= verified_slots)) || fail 'burst exceeds verified slot capacity'
  slot_lock
  if ! prepare_registration "$slot" "$seq"; then
    slot_unlock
    # Back off without the registration lock or an engine. The next systemd
    # start rechecks the hold, disk, receipt and cutoff before doing any work.
    printf 'ci-burst: slot %s: registration cleanup is blocked; retrying with backoff\n' "$slot" >&2
    sleep 60
    return 1
  fi
  slot_unlock
  open_template "$count"
  start_engine "$slot"
  close_template
  start_dind "$slot"
  slot_lock
  [[ -f $state/on && ! -f $state/draining && ! -f $hold ]] || return 0
  count=$(pool_slots) || fail 'missing configured slot count'
  ((slot <= count)) || fail 'slot is not part of this burst'
  check_disk_reserve "$count"
  check_verification slot "$seq" "$slot"
  ((count <= verified_slots)) || fail 'burst exceeds verified slot capacity'
  [[ ! -e $state/registration-$slot ]] || fail "slot $slot still owns a runner registration"
  name="wsl-merge-$slot-$(</proc/sys/kernel/random/uuid)"
  # The registrar chooses the group and the labels (`wsl-pool` is the PC's own: a job asking it can only ever wait for
  # the PC), and refuses while GitHub does not show the group confined to myParcelle.
  [[ $(cut_seq) == "$seq" && ! -f $hold ]] || return 0
  record_registration "$slot" "$name"
  if ! response=$(registrar mint "$name"); then
    slot_unlock
    printf 'ci-burst: slot %s: JIT registration failed; retrying with backoff\n' "$slot" >&2
    sleep 60
    return 1
  fi
  id=$(jq -er '.runner.id | select(type == "number" and . > 0 and floor == .)' <<<"$response")
  record_registration "$slot" "$name" "$id"
  encoded=$(jq -er '.encoded_jit_config | strings | select(test("^[A-Za-z0-9+/=]+$"))' <<<"$response")
  [[ $(cut_seq) == "$seq" && ! -f $hold ]] || return 0
  ACTIONS_RUNNER_INPUT_JITCONFIG=$encoded start_runner "$slot" /usr/local/bin/myparcelle-ci-entry job
  hold_lock
  if [[ $(cut_seq) == "$seq" && -f $state/on && ! -f $state/draining && ! -f $hold ]]; then
    # Type=exec only acknowledges execution. Registration and actual runner
    # startup clear this slot's block, never another slot's newer refusal.
    rm -f -- "$store_dir/start-blocked" "$store_dir/start-blocked-$slot" || :
    # A previous larger pool can leave failures for slots no longer
    # configured. Only an actually started runner retires those incidents.
    for ((retired = count + 1; retired <= max_slots; retired++)); do
      rm -f -- "$store_dir/start-blocked-$retired" || :
    done
  fi
  hold_unlock
  slot_unlock
  # Runner output and its diagnostic files stay inside the fixed job store.
  wait_runner "$slot" >/dev/null
  # Re-register only if the toggle remains on; cleanup runs before restart.
  [[ ! -f $state/on || -f $hold ]]
}

# Runs before opening a fresh engine, with the registration lock held.
# ExecStopPost requests teardown; verify it actually finished before
# retaining an offline, still-assigned predecessor.
prepare_registration() {
  local slot=$1 seq=$2 rc=0
  [[ $(cut_seq) == "$seq" && -f $state/on && ! -f $state/draining && ! -f $hold ]] || return 1
  forget "$slot" deferred || rc=$?
  ((rc == 0 || rc == 2)) || return 1
  [[ $(cut_seq) == "$seq" && -f $state/on && ! -f $state/draining && ! -f $hold ]] || return 1
  rc=0
  forget "$slot" || rc=$?
  if ((rc == 2)) && [[ ! -e $state/registration-$slot-deferred ]]; then
    engine_teardown "$slot" || return 1
    mv -T -- "$state/registration-$slot" "$state/registration-$slot-deferred" || return 1
    sync "$state" || return 1
    printf 'ci-burst: slot %s: predecessor is offline but still assigned; retained for cleanup on the next recycle or attestation\n' "$slot" >&2
  else
    return "$rc"
  fi
}

# 2 means a positively identified offline, assigned runner, not an API failure;
# 3 that dev-01's PC registrar could not be reached. Every other refusal is 1.
forget() {
  local slot=$1 path=$state/registration-$1 status entry name id rc=0
  local -a registration
  [[ ${2:-} != deferred ]] || path+=-deferred
  [[ -e $path ]] || return 0
  mapfile -t registration <"$path" || return 1
  name=${registration[0]}
  entry=$(find_registration "$name") || rc=$?
  if ((rc == 3)); then
    printf 'ci-burst: slot %s: dev-01 PC registrar unreachable while reading the previous GitHub registration; record retained\n' "$slot" >&2
    return 3
  elif ((rc != 0)); then
    printf 'ci-burst: slot %s: could not read previous GitHub registration; record retained\n' "$slot" >&2
    return 1
  fi
  if [[ $entry != '"absent"' ]]; then
    if ! id=$(jq -er '.id | select(type == "number" and . > 0 and floor == .)' <<<"$entry"); then
      printf 'ci-burst: slot %s: previous GitHub registration has no valid runner ID; record retained\n' "$slot" >&2
      return 1
    fi
    if [[ -n ${registration[1]:-} && ${registration[1]} != "$id" ]]; then
      printf 'ci-burst: slot %s: GitHub lists runner %s under the recorded name, not the recorded runner %s; record retained\n' \
        "$slot" "$id" "${registration[1]}" >&2
      return 1
    fi
    case $(jq -r 'select((.busy | type) == "boolean") | [.status,.busy] | join(":")' <<<"$entry") in
      offline:true)
        [[ ${registration[1]:-} == "$id" ]] && return 2
        printf 'ci-burst: slot %s: previous GitHub registration is offline but assigned to a job, and its runner ID was never recorded; record retained\n' "$slot" >&2
        return 1
        ;;
      offline:false) ;;
      *)
        printf 'ci-burst: slot %s: previous GitHub registration is not confirmed offline and idle; record retained\n' "$slot" >&2
        return 1
        ;;
    esac
    rc=0
    status=$(registrar delete "$id") || rc=$?
    if ((rc != 0)); then
      # Whether GitHub received the DELETE is unknown; the next lookup decides.
      if registrar_unreached "$rc"; then
        printf 'ci-burst: slot %s: dev-01 PC registrar unreachable during GitHub DELETE; record retained\n' "$slot" >&2
        return 3
      fi
      printf 'ci-burst: slot %s: GitHub DELETE transport failure; record retained\n' "$slot" >&2
      return 1
    fi
    case $status in
      204) ;;
      404)
        rc=0
        entry=$(find_registration "$name") || rc=$?
        if ((rc == 3)); then
          printf 'ci-burst: slot %s: dev-01 PC registrar unreachable while confirming the removal; record retained\n' "$slot" >&2
          return 3
        elif ((rc != 0)) || [[ $entry != '"absent"' ]]; then
          printf 'ci-burst: slot %s: GitHub DELETE returned 404 but the registration is not confirmed absent; record retained\n' "$slot" >&2
          return 1
        fi
        ;;
      *)
        printf 'ci-burst: slot %s: GitHub DELETE returned HTTP %s; record retained\n' "$slot" "$status" >&2
        return 1
        ;;
    esac
  fi
  rm -- "$path" || return 1
  sync "$state"
}

clean_slot() {
  local slot=$1
  check_slot "$slot"
  # Local only, and nothing else: no network and no lock in a unit's ExecStopPost.
  # A runner registration still on record is removed by the next start of the slot.
  stop_engine "$slot"
}

# The guest runs, and is attested, in the one networking mode this host
# declares (fleet/machines/wsl/address.nix); a mode change needs a WSL restart.
check_host() {
  local mode
  mode=$(/bin/wslinfo --networking-mode)
  [[ $mode == "$WSL_CI_NETWORKING_MODE" ]] ||
    fail "WSL networking mode is $mode but this generation declares $WSL_CI_NETWORKING_MODE; restart WSL (wsl --shutdown from Windows)"
  case $mode in
    nat)
      ip -4 route get "$WSL_CI_NAT_PROBE" | grep -Eq '\bvia (10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)[^ ]+ dev eth0\b' ||
        fail 'expected an RFC1918 gateway on the WSL NAT uplink'
      ;;
    mirrored)
      # The guest owns the host's LAN address; its inbound default is this table, from boot.
      nft list table inet myparcelle_ci_wsl_inbound >/dev/null 2>&1 ||
        fail 'the mirrored inbound guard (myparcelle-ci-wsl-inbound-guard.service) is not loaded'
      ip -4 route get "$WSL_CI_NAT_PROBE" | grep -Eq '\bvia (10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)[^ ]+ dev [a-zA-Z0-9._-]+\b' ||
        fail 'expected an RFC1918 gateway on the uplink the host shares with WSL'
      ;;
    *) fail "WSL networking mode $mode is not approved" ;;
  esac
}

# Every Windows probe runs a Windows program through the `WSLInterop` binfmt_misc entry, which NixOS-WSL registers
# at boot from this generation (wsl.interop.register, written by systemd-binfmt). Another distro of the same VM can
# remove it (15 December, 16:15Z: booting the old Ubuntu distro did); the probes then return nothing, which is not a
# capacity problem. The entry is restored once by registering this generation's own `WSLInterop` line (from its
# binfmt.d file) and nothing else: restarting systemd-binfmt would first unregister every handler, other distros'
# included. If it is still missing, no probe runs, the probes fail with this reason, and the pool still fails closed.
interop_binfmt=/proc/sys/fs/binfmt_misc/WSLInterop
interop_reason='Windows interop unavailable (WSLInterop binfmt missing, and re-registering it failed); restart the WSL distribution'
interop_ready() {
  [[ $(head -n 1 "$interop_binfmt" 2>/dev/null) == enabled ]]
}
# The kernel's one interface for it: a registration line written to binfmt_misc's `register` file.
register_binfmt() {
  printf '%s\n' "$1" >"${interop_binfmt%/*}/register"
}
restore_interop() {
  local line
  interop_ready && return 0
  printf 'ci-burst: %s\n' 'Windows interop unavailable (WSLInterop binfmt missing); re-registering it from this generation' >&2
  line=$(grep -m 1 '^:WSLInterop:' "$WSL_CI_BINFMT_CONF") || return 1
  # One restorer at a time: a restarting slot and the disk guard can both find it missing before either holds the
  # control lock. Readiness is checked again under this short lock, so nobody removes or re-registers an entry
  # another caller has just restored.
  (
    flock 8
    interop_ready && exit 0
    # A disabled entry is replaced, not left in the way of the registration.
    if [[ -e $interop_binfmt ]]; then printf '%s' -1 >"$interop_binfmt" || exit 1; fi
    # The kernel refuses a name it already has (EEXIST): a writer outside this lock may have won, which is success.
    register_binfmt "$line" || interop_ready
  ) 8>"$runtime/interop.lock" || return 1
  interop_ready
}

windows_storage() {
  local powershell=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
  [[ -x $powershell ]] || fail 'cannot inspect native Windows network and VHD storage'
  # shellcheck disable=SC2016 # PowerShell, not Bash, expands this script.
  timeout 15s "$powershell" -NoProfile -NonInteractive -Command '
      $ErrorActionPreference = "Stop"
      $distro = @(Get-ChildItem "HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss" |
        Get-ItemProperty | Where-Object DistributionName -eq "atyrode-nixos")
      if ($distro.Count -ne 1) { throw "Managed WSL distro not found" }
      $path = $distro[0].BasePath -replace "^\\\\\?\\", ""
      $drive = [System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($path))
      $routes = @(Get-NetRoute -AddressFamily IPv4 -PolicyStore ActiveStore -NextHop "0.0.0.0" |
        Select-Object -ExpandProperty DestinationPrefix -Unique)
      $vhdx = Get-Item -LiteralPath (Join-Path $path "ext4.vhdx")
      [pscustomobject]@{available = $drive.AvailableFreeSpace; vhdxBytes = $vhdx.Length; onLink = $routes} |
        ConvertTo-Json -Compress
    ' | tr -d '\r' | python3 "$canary" --windows-disk
}

windows_disk() {
  local profile
  profile=$(windows_storage) || return 1
  printf '%s\n' "${profile%% *}"
}

pool_slots() {
  local count
  count=$(<"$state/on") || return 1
  [[ $count =~ ^[1-4]$ ]] && ((count <= max_slots)) || return 1
  printf '%s\n' "$count"
}

check_disk_reserve() {
  local count=${1:-1} free
  restore_interop || fail "$interop_reason"
  if ! free=$(windows_disk) || [[ ! $free =~ ^[0-9]+$ ]] || ((free < reserve_kib + count * slot_kib)); then
    fail "Windows VHD drive cannot cover $count full job slices above its native reserve"
  fi
  if [[ ${2:-} == report ]]; then printf '%s\n' "$free"; fi
}

verify_disk_reserve() {
  local insufficient=$((reserve_kib + slot_kib - 1))
  check_disk_reserve
  # Exercise the production guard with failed interop and with just under a
  # full slot above the reserve, regardless of the host's actual free space.
  if (
    windows_disk() { return 1; }
    check_disk_reserve
  ) 2>/dev/null; then
    fail 'failed-measurement guard did not close'
  fi
  if (
    windows_disk() { printf '%d\n' "$insufficient"; }
    check_disk_reserve
  ) 2>/dev/null; then
    fail 'native admission omitted the unmaterialized job slice'
  fi
  printf '%s\n' 'PASS: failed measurement and insufficient native reserve plus job slice both denied admission'
}

guard_disk() (
  local count seq free reason='' cut_status=0 interop=1
  mountpoint --quiet "$state" || return 0
  [[ -f $activation_inhibit || -f $state/draining ]] || return 0
  seq=$(cut_seq)
  # WSL interop can take seconds. Never hold control or hold admission while
  # measuring. Compare the raw free space with the *current* slot count.
  # Without interop no probe runs (another binfmt handler could answer for it): capacity is unavailable.
  free=''
  if restore_interop; then free=$(windows_disk) || free=''; else interop=0; fi

  control_lock
  hold_lock
  if [[ -e $runtime/apply-drain ]]; then
    read -r _ count <"$runtime/apply-drain"
    [[ $count =~ ^[1-4]$ ]] || count=$max_slots
    if [[ $(cut_seq) == "$seq" ]] && ! { [[ $free =~ ^[0-9]+$ ]] && ((free >= reserve_kib + count * slot_kib)); }; then
      reason='Windows disk/network guard requires immediate stop during graceful drain'
    fi
  elif [[ -f $state/draining || (-f $activation_inhibit && ! -f $state/on) ]]; then
    reason='completing an interrupted drain'
  elif [[ -f $state/on && -f $activation_inhibit ]]; then
    # A hold alone is not a stop: apply may be preparing to wait for jobs.
    # If off already cut but lost control admission, finish that stop here.
    if [[ ! -e $runtime/lifted ]] ||
      { [[ $(cut_seq) == "$seq" ]] &&
        ! { count=$(pool_slots) && [[ $free =~ ^[0-9]+$ ]] && ((free >= reserve_kib + count * slot_kib)); }; }; then
      reason='packet cutoff or Windows disk/network guard requires immediate stop'
    fi
  fi
  if [[ -z $reason ]]; then
    # A subsequent off can cut and get control, rather than fall between a
    # healthy decision and release of the control lock.
    control_unlock
    hold_unlock
    return 0
  fi
  hold_unlock
  # The probe could not run at all: say why, rather than blame the disk.
  if ((interop == 0)) && [[ $reason == *'Windows disk/network guard'* ]]; then reason="$interop_reason (failing closed: the pool stops)"; fi
  printf 'ci-burst: %s\n' "$reason" >&2
  cut_for_stop plain || cut_status=$?
  turn_off_locked
  [[ $cut_status == 0 ]] || fail 'the pool stopped but its packet cutoff could not be applied'
)

cpu_memory_slots() {
  local count mem_slots
  count=$((($(nproc) - 2) / 3))
  mem_slots=$((($(awk '/^MemTotal:/ {print $2}' /proc/meminfo) - WSL_CI_MEMORY_RESERVE_GIB * gib_kib) / (WSL_CI_MEMORY_MAX_GIB * gib_kib)))
  ((count <= mem_slots)) || count=$mem_slots
  ((count <= max_slots)) || count=$max_slots
  printf '%d\n' "$count"
}

capacity_reserve_kib() {
  local staging_kib=0
  template_is_current || staging_kib=$slot_kib
  printf '%d\n' "$((reserve_kib + staging_kib))"
}

capacity_slots() {
  local job_credit_kib=$1 available native count disk_slots headroom
  headroom=$(capacity_reserve_kib) || fail 'cannot calculate disk reserve and template staging headroom'
  [[ $headroom =~ ^[0-9]+$ ]] || fail 'cannot calculate disk reserve and template staging headroom'
  available=$(df -k --output=avail "$store_dir" | awk 'NR == 2 {print $1}') || fail 'cannot measure guest disk headroom'
  [[ $available =~ ^[0-9]+$ ]] || fail 'cannot measure guest disk headroom'
  ((available >= headroom)) ||
    fail "guest disk has $available KiB free; need $reserve_kib KiB reserve plus $((headroom - reserve_kib)) KiB for template staging"
  # Already allocated jobs.img blocks cover job writes, never template staging.
  # Windows gets no credit: those guest blocks may not yet be backed in its VHD.
  available=$((available + job_credit_kib))
  count=$(cpu_memory_slots) || return 1
  restore_interop || fail "$interop_reason"
  native=$(windows_disk) || fail 'Windows disk or network headroom is unverified'
  ((available <= native)) || available=$native
  disk_slots=$(((available - headroom) / slot_kib))
  ((count <= disk_slots)) || count=$disk_slots
  ((count > 0)) || fail 'not enough CPU, RAM or disk for one WSL CI slot with headroom'
  printf '%s\n' "$count"
}

store_capacity() {
  local size blocks payload
  [[ -f $store && ! -L $store ]] || fail 'fixed store unavailable'
  read -r size blocks < <(stat -c '%s %b' -- "$store")
  payload=$((size - control_kib * 1024))
  ((blocks * 512 >= size && payload > 0 && payload % (slot_kib * 1024) == 0)) ||
    fail 'fixed-size store allocation or slot layout changed'
  printf '%d\n' "$((payload / (slot_kib * 1024)))"
}

prepare_store() {
  local size=0 blocks payload legacy_single previous_slice existing=0 count
  if [[ -e $store ]]; then
    [[ -f $store && ! -L $store ]] || fail 'fixed store unavailable'
    read -r size blocks < <(stat -c '%s %b' -- "$store")
    payload=$((size - control_kib * 1024))
    legacy_single=$((WSL_CI_LEGACY_SINGLE_DISK_GIB * gib_kib * 1024))
    previous_slice=$((WSL_CI_PREVIOUS_DISK_GIB * gib_kib * 1024))
    # Older layouts can be resized while the pool is off. Do not treat
    # arbitrary noncurrent geometry as ours, even if it is fully allocated.
    if ((payload == legacy_single)) ||
      ((payload >= previous_slice && payload <= 4 * previous_slice && payload % previous_slice == 0)); then
      ((blocks * 512 >= size)) || fail 'legacy fixed store is not fully allocated'
    else
      existing=$(store_capacity) || return 1
    fi
    # A previous resize may have reserved blocks beyond EOF before dying.
    # Reclaim them under the storage lock before measuring guest capacity.
    "$storage" reconcile 0 || fail 'could not reconcile unused fixed-store allocation'
    blocks=$(stat -c '%b' -- "$store") || return 1
    ((blocks * 512 >= size)) || fail 'fixed store is not fully allocated after reconciliation'
  fi
  # With no jobs.img, the control filesystem must also fit in free space.
  count=$(capacity_slots "$((size / 1024 - control_kib))") || return 1
  if ((count > existing)); then
    if [[ -e $store ]]; then
      "$storage" resize "$count"
    else
      "$storage" prepare "$count"
    fi
  fi
  (($(store_capacity) >= count)) || fail 'fixed store allocation failed'
  check_disk_reserve "$count"
  open_state
  provisioned_slots=$count
}

storage_status() {
  local profile free vhdx
  restore_interop || fail "$interop_reason"
  profile=$(windows_storage)
  read -r free vhdx <<<"$profile"
  printf 'windows_free_kib=%s vhdx_bytes=%s\n' "$free" "$vhdx"
  if [[ -f $store ]]; then
    stat -c 'fixed_ci_store_bytes=%s allocated_512byte_blocks=%b' "$store"
  fi
}

validate_canary_address() {
  local name=$1 address=$2 gateway4=$3 uplink=$4 route
  local -a scope=()
  if [[ $address == *%eth0 ]]; then scope=(oif eth0); fi
  route=$(LC_ALL=C ip -j route get "${address%\%eth0}" "${scope[@]}" 2>&1) || {
    if [[ $name == @(windows6|lan6) && $route == *'Network is unreachable'* ]]; then
      printf 'unrouted\n'
      return
    fi
    return 1
  }
  case $name in
    host4 | host6) jq -e '.[0].type == "local"' <<<"$route" >/dev/null ;;
    # Mirrored: Windows answers on the loopback the guest shares with it.
    windows4)
      if [[ $WSL_CI_NETWORKING_MODE == mirrored ]]; then
        [[ $address == 127.0.0.1 ]] && jq -e '.[0].type == "local"' <<<"$route" >/dev/null
      else
        [[ $address == "$gateway4" ]]
      fi
      ;;
    windows6)
      if [[ $WSL_CI_NETWORKING_MODE == mirrored ]]; then
        # Microsoft excludes IPv6 localhost in mirrored mode: no Windows positive control exists.
        # The address is still probed by every worker and UID; its IPv6 denial stands on the
        # all-IPv6 deny and the host6 and fleet6 controls.
        [[ $address == ::1 ]] && printf 'unrouted\n'
      else
        jq -e '.[0].dev == "eth0" and .[0].type != "local"' <<<"$route" >/dev/null
      fi
      ;;
    lan4)
      [[ $address != "$gateway4" && $address =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.) ]] &&
        jq -e --arg uplink "$uplink" '.[0].dev == $uplink and .[0].type != "local"' <<<"$route" >/dev/null
      ;;
    lan6)
      [[ $address =~ ^[fF][cCdD] ]] &&
        jq -e --arg uplink "$uplink" '.[0].dev == $uplink and .[0].type != "local"' <<<"$route" >/dev/null
      ;;
    fleet4) [[ $address == "$ci_public_ipv4" || $address == "$dev_public_ipv4" ]] ;;
    fleet6) jq -e '.[0].dev == "fleet" and .[0].type != "local"' <<<"$route" >/dev/null ;;
    imds4) [[ $address == "$WSL_CI_METADATA_IPV4" ]] ;;
    imds6) [[ $address == fd00:ec2::254 ]] ;;
  esac
}

deny_packets() {
  nft -j list table inet myparcelle_ci_wsl |
    jq -er '
          [.nftables[].counter? | select(.name == "deny_tcp" or .name == "deny_udp")]
          | sort_by(.name)
          | if length == 2 then map(.packets) | @tsv else error("egress counters absent") end
        '
}

# Prints the TCP and UDP packets the deny chain dropped towards one canary,
# from the per-destination deny sets (address, protocol and port).
target_denials() {
  local item=$1 name endpoint address port
  name=${item%%=*}
  endpoint=${item#*=}
  port=${endpoint##*:}
  address=${endpoint%:*}
  address=${address#\[}
  address=${address%\]}
  address=$(python3 "$canary" --check-ip "${address%\%eth0}" "${name: -1}") || return 1
  {
    nft -j -nn list set inet myparcelle_ci_wsl denied4
    nft -j -nn list set inet myparcelle_ci_wsl denied6
  } | jq -ers --arg address "$address" --argjson port "$port" '
        [.[].nftables[].set? // empty | .elem[]? | .elem? | objects
          | select(.val.concat[0] == $address and .val.concat[2] == $port)] as $hits
        | [6, 17] | map(. as $protocol | [$hits[] | select(.val.concat[1] == $protocol) | .counter.packets] | add // 0)
        | @tsv'
}

# An apply holds a shared lease from preflight to completion. No startup or
# proof may overlap it; once jobs can start the marker survives until drain.
exclude_activation() {
  exec 7<"$activation_lease" || fail 'WSL apply interlock is missing'
  flock -x -n 7 || fail 'atyrode apply is in progress; wait before changing or verifying WSL CI'
}

# Probe while holding control, never wait on a stop that still needs control.
# Do not keep this lock across startup: a later stop must cut immediately.
exclude_console_stop() {
  flock -n "$runtime/console-stop" true || fail 'a console stop is still in progress'
}

turn_on() (
  local count store_slots slot verified_slots
  local mode=${1:-on} seq
  local restore_generation=${3:-} restore_request=${4:-} restore_record=${5:-}
  control_lock
  exclude_activation
  seq=$(cut_seq)
  exclude_console_stop
  # Only console `on` supplies a hold to release. Take control and exclude
  # apply first; never release an in-flight drain's or verifier's reservation,
  # or a stop that replaced the hold since the command was issued.
  if [[ $mode == on && -n ${2:-} ]]; then
    if [[ -e $apply_marker || -s $auto_request ]] || ! attest_idle; then
      fail 'an apply or attestation holds the pool; wait for it to finish'
    fi
    release_hold_if_unchanged "$2" || fail 'operator hold changed or could not be released; not starting'
    printf '%s\n' 'Operator hold released; automatic starts are allowed.'
  fi
  if [[ $mode == restore ]]; then
    hold_lock
    if ! restore_authorized "${2:-}" "$restore_generation" "$restore_request" "$restore_record"; then
      hold_unlock
      return 3
    fi
    # Keep the intent adoptable until we hold control and the activation
    # lease. A successor drain can otherwise see an off pool and no hold.
    if [[ -f $hold ]]; then
      if [[ $(marker_field hold) != taken || $(hold_id "$hold") != "$2" ]]; then
        hold_unlock
        return 3
      fi
      rm -f -- "$hold"
      sync "$store_dir"
    fi
    hold_unlock
  fi
  if [[ -f $hold ]]; then
    [[ $mode != restore ]] || return 3
    [[ $mode != resume ]] || return 0
    fail 'operator hold is set; release it from the local console'
  fi
  if [[ $mode == resume && (! -f $store || -e $activation_inhibit) ]]; then return 0; fi
  open_state
  if [[ -f $state/draining || (-f $activation_inhibit && ! -f $state/on) ]]; then
    [[ $mode != resume ]] || return 0
    fail 'an interrupted drain is pending; finish it with ci-burst off'
  fi
  if [[ $mode == resume && ! -f $state/on ]]; then return 0; fi
  check_host
  # Already ON: finish the start instead of refusing. A start interrupted after it saved ON, or a slot that failed or
  # stopped, left the pool ON with fewer slots running, and `on` used to refuse until `off` (8 December: the owner had
  # to run off and on by hand). The saved slot count is kept; `off` is still how the count changes.
  local saved=
  if [[ -f $state/on && $mode == on ]]; then saved=$(pool_slots) || fail 'invalid saved slot count'; fi
  [[ -s $registrar_key ]] || fail 'the PC registrar key is not placed'
  check_verification "$mode" "$seq" "${2:-}"
  store_slots=$(store_capacity) || return 1
  count=$(capacity_slots "$((store_slots * slot_kib))") || return 1
  ((count <= store_slots)) || count=$store_slots
  ((count <= verified_slots)) || count=$verified_slots
  if [[ -n $saved ]]; then
    # Refused before any state changes: lowering the count would leave the surplus slots running.
    ((saved <= count)) || fail "the saved $saved slots no longer fit ($count do); run ci-burst off, then ci-burst on"
    count=$saved
  fi
  systemctl start "$prefix-space-guard.timer" || fail 'could not start the WSL CI space guard'
  slot_lock
  hold_lock
  if [[ $mode == restore ]]; then
    restore_authorized "$2" "$restore_generation" "$restore_request" "$restore_record" || return 3
  fi
  if [[ -f $hold ]]; then
    [[ $mode != restore ]] || return 3
    fail 'operator hold was set during startup'
  fi
  # The operator's button (`button-on`): still the pool it was offered for, at the transition itself.
  [[ -z ${button_epoch:-} ]] || button_holds off
  touch "$activation_inhibit" || fail 'cannot set the WSL apply interlock'
  printf '%s\n' "$count" >"$state/on" || fail 'could not save the slot count'
  # Who started the pool, read by `idle-off` under the hold lock: `on` (the console, or a remote `on` the operator
  # asked for) is manual, even on a pool already on; the autoscaler's `auto-on` marks only a pool that was off, so it
  # never takes over a manual one. A resume or a restore keeps what was there.
  if [[ $mode == on && ($start_owner == manual || -z $saved) ]]; then
    printf '%s\n' "$start_owner" >"$state/mode" || fail 'could not save who started the pool'
  fi
  if [[ $mode != resume ]]; then rm -f -- "$apply_marker"; fi
  hold_unlock
  slot_unlock
  # A stop requested since this start began wins, even after admission.
  if ! lift_cut "$seq" absent; then
    start_cancelled "$seq" && return 3
    rm -f -- "$state/on"
    fail 'the pool cutoff could not be lifted; no slots were started'
  fi
  for ((slot = 1; slot <= count; slot++)); do
    start_cancelled "$seq" && return 3
    if ! systemctl start "$(slot_unit "$slot")"; then
      start_cancelled "$seq" && return 3
      fail "could not start slot $slot; run ci-burst off before retrying"
    fi
  done
  # Hand control back while stop admission is still excluded. A later off
  # always gets its own chance at teardown rather than losing to this start.
  hold_lock
  if [[ $(cut_seq) != "$seq" || -f $hold ]]; then
    hold_unlock
    start_cancelled "$seq" && return 3
    fail 'startup cancellation changed unexpectedly; run ci-burst off'
  fi
  exec 7<&-
  control_unlock
  printf 'WSL burst on: %d slots\n' "$count"
  hold_unlock
)

# A stop cuts before it tries the control lock. If startup owns the lock,
# startup must do the local teardown itself rather than leave a cut ON pool.
start_cancelled() {
  local cancelled=no
  hold_lock
  if [[ $(cut_seq) != "$1" || -f $hold ]]; then
    touch "$state/draining" || fail 'could not mark the cancelled startup'
    rm -f -- "$state/on" || fail 'could not clear the cancelled startup'
    cut_locked || printf '%s\n' 'ci-burst: could not cut the cancelled startup; stopping its slots locally' >&2
    cancelled=yes
  fi
  hold_unlock
  [[ $cancelled == yes ]] || return 1
  stop_slots_locally
  printf '%s\n' 'ci-burst: a stop superseded startup; the pool stays off' >&2
}

attest_reserve() {
  local seq reserved
  [[ $# == 3 ]] || fail 'run sudo ci-burst attest'
  attest_caller || fail 'run sudo ci-burst attest'
  control_lock
  exclude_activation
  seq=$(cut_seq)
  [[ $(readlink -f /run/current-system) == "$2" &&
  $(burst_status) == 'WSL burst off: 0 active slots'* ]] ||
    fail 'generation changed or burst is not off'
  slot_lock
  hold_lock
  check_auto_attestation_scope
  if [[ $(hold_id "$hold") != "$3" ]]; then
    hold_unlock
    fail 'operator hold changed before attestation; preserving it'
  fi
  if [[ $3 == absent ]]; then
    replace_hold "$hold"
    sync "$store_dir"
  fi
  reserved=$(hold_id "$hold")
  hold_unlock
  if [[ -f $store ]]; then
    open_state
    rm -f -- "$state/verified" "$state/verified.pending"
    sync "$state"
  fi
  # The probes need the network: the cutoff is lifted for the attestation
  # (the pool is off, so only the verifier's own probes flow) and restored on
  # every exit path (attest-cut, from the attestation's exit trap, and
  # attest-finish). The egress unit creates the cutoff chains first.
  systemctl start "$prefix-egress.service"
  lift_cut "$seq" "$reserved" "attest:$reserved" || fail 'a stop was requested since the attestation began; it was not started'
  # Any failure from here on restores the cut (only while this attestation still owns the lift).
  # shellcheck disable=SC2064
  trap "cut_pool_if_owned 'attest:$reserved' || :" EXIT
  reconcile_registrations
  attest_preflight
  trap - EXIT
  # The hold this attestation reserved and lifted under, not a re-read of a replaceable file.
  printf '%s\n' "$reserved"
}

burst_status() {
  local status=off active=0 configured=0 slot held=no
  [[ ! -f $hold ]] || held=yes
  if mountpoint --quiet "$state"; then
    if [[ -f $state/draining || (-f $activation_inhibit && ! -f $state/on) ]]; then
      status=draining
    elif [[ -f $state/on ]]; then
      configured=$(pool_slots) || fail 'invalid saved slot count'
      status=on
    fi
  elif [[ -f $store ]]; then
    status='stopped (saved toggle not mounted)'
  fi
  for ((slot = 1; slot <= max_slots; slot++)); do
    if systemctl is-active --quiet "$(slot_unit "$slot")"; then
      active=$((active + 1))
    fi
  done
  printf 'WSL burst %s: %d active slots; operator hold=%s; configured slots=%d\n' "$status" "$active" "$held" "$configured"
}

# While the pool is not on: the runner registrations still on record locally, by
# slot, without asking GitHub. Each is checked with dev-01 before an attestation
# or a slot start goes on; what GitHub shows for it is not known here.
registration_records() {
  local slot path note
  mountpoint --quiet "$state" || return 0
  for ((slot = 1; slot <= max_slots; slot++)); do
    for path in "$state/registration-$slot" "$state/registration-$slot-deferred"; do
      [[ -e $path ]] || continue
      note=
      [[ $path != *-deferred ]] || note=' (last seen on GitHub offline but assigned to a job)'
      printf 'Slot %d: a previous runner registration is on record%s; the next attestation or slot start checks it with dev-01 before going on.\n' \
        "$slot" "$note"
    done
  done
}

# A single bounded inventory request, only when there are registrations to
# check. IDs from retired UUIDs never count toward current physical capacity.
github_capacity() {
  local configured=$1 request_max_time=5 slot record id name reply rows has_record=no
  local -a records=()
  for ((slot = 1; slot <= configured; slot++)); do
    if [[ -f $state/registration-$slot ]] && record=$(<"$state/registration-$slot"); then
      records+=("$record")
      has_record=yes
    else
      records+=("")
    fi
  done
  if [[ $has_record == no ]]; then
    printf 'GitHub capacity: not measured (no current registrations on record).\n'
    return 0
  fi
  if [[ -s $registrar_key ]] &&
    reply=$(registrar list 2>/dev/null) &&
    rows=$(jq -ce '
      select((.total_count | type == "number") and (.runners | type == "array"))
      | {complete: (.total_count == (.runners | length)), runners}
    ' <<<"$reply" 2>/dev/null); then
    local idle=0 busy=0 detail label
    for ((slot = 1; slot <= configured; slot++)); do
      record=${records[slot - 1]}
      name=${record%%$'\n'*}
      id=${record#*$'\n'}
      if [[ ! -e $state/registration-$slot && -z $record ]]; then
        label='no current registration'
      elif [[ ! -f $state/registration-$slot || $(<"$state/registration-$slot") != "$record" || ! $id =~ ^[1-9][0-9]*$ ]]; then
        label='starting or recycling (not confirmed)'
      else
        label=$(jq -er --arg name "$name" --arg id "$id" '
          [.runners[] | select(.name == $name and (.id | tostring) == $id)] as $found
          | if ($found | length) == 0 then
              if .complete then "absent from GitHub" else "unknown (inventory truncated)" end
            elif ($found | length) != 1 then "unknown"
            else $found[0] | select((.busy | type) == "boolean") | [.status, .busy] | join(":")
              | {"online:false":"online / idle","online:true":"online / busy",
                 "offline:false":"offline / idle","offline:true":"offline / assigned"}[.] // "unknown"
            end
        ' <<<"$rows" 2>/dev/null) || label=unknown
      fi
      case "$label" in
        'online / idle') idle=$((idle + 1)) ;;
        'online / busy') busy=$((busy + 1)) ;;
      esac
      printf -v detail '%s  Slot %d: %s.\n' "${detail:-}" "$slot" "$label"
    done
    printf 'GitHub capacity (%s): %d of %d confirmed online (%d idle, %d busy).\n%s' \
      "$(date -u +%FT%TZ)" "$((idle + busy))" "$configured" "$idle" "$busy" "$detail"
  else
    printf 'GitHub capacity: unknown (runner inventory unavailable).\n'
  fi
}

verify_toggle_authorization() {
  local username got helper command denial dir
  local -a verbs=(on off status auto-on idle-off epoch button-on button-off apply-drain apply-abort)
  local -a helpers=("$WSL_CI_TOGGLE_ON" "$WSL_CI_TOGGLE_OFF" "$WSL_CI_TOGGLE_STATUS" "$WSL_CI_TOGGLE_AUTO_ON" "$WSL_CI_TOGGLE_IDLE_OFF" "$WSL_CI_TOGGLE_EPOCH" "$WSL_CI_TOGGLE_BUTTON_ON" "$WSL_CI_TOGGLE_BUTTON_OFF" "$WSL_CI_TOGGLE_APPLY_DRAIN" "$WSL_CI_TOGGLE_APPLY_ABORT")
  local -a forbidden=(attest attest-auto attest-failed traffic-sample attest-reserve attest-cut attest-images attest-probe attest-finish verify resume run-slot clean-slot check-disk verification-status storage-status warm release)
  for dir in "$runtime" "$store_dir"; do
    if runuser -u "$prefix" -- test -x "$dir"; then fail "CI UID can traverse template parent $dir"; fi
  done
  for username in "$WSL_CI_OPERATOR" "$WSL_CI_REMOTE_OPERATOR" "$prefix" "$WSL_CI_FETCH_USER"; do
    for command in "${forbidden[@]}"; do
      got=0
      runuser -u "$username" -- "$WSL_CI_CLI" "$command" >/dev/null 2>&1 || got=$?
      ((got == 64)) || fail "$username reached privileged ci-burst verb $command"
    done
    got=0
    runuser -u "$username" -- "$WSL_CI_CLI" off --hold >/dev/null 2>&1 || got=$?
    ((got == 64)) || fail "$username passed an argument to the fixed off helper"
    for command in "${verbs[@]}"; do
      got=0
      runuser -u "$username" -- "$WSL_CI_CLI" "$command" unexpected >/dev/null 2>&1 || got=$?
      ((got == 64)) || fail "$username passed arguments to ci-burst $command"
    done
  done
  runuser -u "$WSL_CI_OPERATOR" -- env -u SHELL "$WSL_CI_CLI" status ||
    fail 'unprivileged operator status failed'
  # Neither the CI, fetch nor remote identity can start the post-apply
  # attestation or write its root-only request.
  for username in "$WSL_CI_REMOTE_OPERATOR" "$prefix" "$WSL_CI_FETCH_USER"; do
    got=0
    denial=$(runuser -u "$username" -- env -u SHELL LC_ALL=C \
      systemctl start --no-block --no-ask-password "$auto_unit" 2>&1) || got=$?
    if ((got == 0)) || ! grep -Eq 'Access denied|authentication required' <<<"$denial"; then
      fail "$username was not denied starting $auto_unit"
    fi
    if runuser -u "$username" -- touch "$auto_request" 2>/dev/null; then
      fail "$username could write the attestation request"
    fi
  done
  # The drain and its undo belong to the operator at the console, not to the
  # remote toggle identity, which may only switch the pool.
  for helper in "$WSL_CI_TOGGLE_APPLY_DRAIN" "$WSL_CI_TOGGLE_APPLY_ABORT"; do
    for username in "$WSL_CI_REMOTE_OPERATOR" "$WSL_CI_FETCH_USER"; do
      got=0
      denial=$(runuser -u "$username" -- env -u SHELL LC_ALL=C \
        /run/wrappers/bin/pkexec --disable-internal-agent "$helper" 2>&1) || got=$?
      if ((got != 127)) || ! grep -Fq 'Not authorized' <<<"$denial"; then
        fail "$username was not denied ${helper##*/}"
      fi
    done
  done
  for helper in "${helpers[@]}"; do
    # runuser supplies the account's shell, which may not be in /etc/shells.
    # Let pkexec reach polkit rather than mistaking that precheck for a denial.
    # Extra operands make even a mistaken authorization non-mutating.
    got=0
    denial=$(runuser -u "$prefix" -- env -u SHELL LC_ALL=C \
      /run/wrappers/bin/pkexec --disable-internal-agent "$helper" unexpected 2>&1) || got=$?
    if ((got != 127)) || ! grep -Fq 'Not authorized' <<<"$denial"; then
      fail "CI identity did not get a polkit authorization denial for ${helper##*/}"
    fi
    got=0
    runuser -u "$WSL_CI_OPERATOR" -- env -u SHELL /run/wrappers/bin/pkexec --disable-internal-agent \
      "$helper" unexpected >/dev/null 2>&1 || got=$?
    ((got == 64)) || fail "the root toggle helper accepted an argument: ${helper##*/}"
  done
  got=0
  runuser -u "$WSL_CI_OPERATOR" -- env -u SHELL /run/wrappers/bin/pkexec --disable-internal-agent \
    "$WSL_CI_CLI" status >/dev/null 2>&1 || got=$?
  ((got == 127)) || fail 'the generic dispatcher was available through pkexec'
  printf '%s\n' 'PASS: polkit grants alex only fixed on/off/status operations and denies the CI UID'
  printf '%s\n' 'PASS: no CI, fetch or remote identity can start the post-apply attestation or write its request'
}

turn_off() {
  control_lock "${1:-}"
  turn_off_locked
}

turn_off_locked() {
  exclude_activation
  # The packet cutoff is already in force (the dispatcher's first act). No
  # registration lock or GitHub call here, including when a graceful drain is
  # blocked on either: run_slot holds the lock across GitHub's request, and a
  # stop must not wait for the network. The markers are single atomic file
  # operations.
  touch "$activation_inhibit"
  if [[ -f $store ]]; then
    open_state
    touch "$state/draining"
    rm -f -- "$state/on"
    sync "$state"
  fi
  # Stop first, locally and at once: no network call stands between the owner
  # and silence. A job in flight is abandoned (GitHub fails it); that is the
  # price of an immediate stop on a saturated line.
  printf '%s\n' 'Stopping the slots now (local; running jobs are abandoned)...'
  stop_slots_locally
}

# Called with the control lock and exclusive activation lease. Registrations
# on disk are intentionally retained for the next start or attestation.
stop_slots_locally() {
  local slot
  local -a units=()
  for ((slot = 1; slot <= max_slots; slot++)); do
    units+=("$(slot_unit "$slot")" "$(engine_unit "$slot")" "$(slice_unit "$slot")")
  done
  systemctl stop "${units[@]}" || fail 'could not stop the slot units; retry off'
  for ((slot = 1; slot <= max_slots; slot++)); do
    finish_engine_stop "$slot"
  done
  discard_staging
  printf '%s\n' 'Slots stopped.'
  # No network afterwards either: a runner registration still on record is
  # removed by the next start (run_slot retries it under its own bounds).
  rm -f -- "$runtime/apply-drain"
  if [[ -f $store ]]; then
    rm -f -- "$state/draining"
    sync "$state"
  fi
  rm -f -- "$activation_inhibit"
  if [[ -f $store ]]; then
    printf 'WSL burst off: no listening runners\n'
  else
    printf 'WSL burst off: no store or runners\n'
  fi
}

# The operator's Discord button, relayed by dev-01 (`button-on`, `button-off`): one line on standard input,
# `<epoch> <deadline>`, the epoch dev-01 read before the pool state the button was offered for and the request's
# absolute expiry (Unix seconds). The epoch is this boot's ID and its cut count: a console stop then start in between
# leaves the pool in the same state but moves the count, and a reboot (which restarts the count in /run) changes the
# ID, so a button pressed for an earlier pool never acts on a later one.
epoch() {
  printf '%s.%s\n' "$(<"${boot_id_file:-/proc/sys/kernel/random/boot_id}")" "$(cut_seq)"
}
button_request() {
  local line=
  IFS= read -r -t 5 -n 64 line || [[ -n $line ]] || fail 'button: no request on standard input'
  [[ $line =~ ^([0-9a-f-]{36}\.[0-9]{1,12})\ ([0-9]{10})$ ]] || fail 'button: malformed request'
  button_epoch=${BASH_REMATCH[1]} button_deadline=${BASH_REMATCH[2]}
}
# With the hold lock held (every cut transition takes it): the button's request still holds for a pool now `$1`.
# Refuses (exits) otherwise, in words dev-01 reads.
button_holds() {
  local pool=off
  if mountpoint --quiet "$state" && [[ -f $state/on ]]; then pool=on; fi
  [[ $(epoch) == "$button_epoch" && $pool == "$1" ]] || fail 'button request is stale'
  (($(date +%s) < button_deadline)) || fail 'button request expired'
}

cut_for_stop() {
  local status=0
  hold_lock
  if [[ $1 == button ]]; then button_holds on; fi
  rm -f -- "$apply_marker" "$runtime/apply-drain"
  cut_locked || status=1
  # The new epoch, read under the lock that made it: what dev-01 reports with the stop.
  cut_epoch=$(epoch)
  cancel_start_blocks || :
  sync "$store_dir"
  hold_unlock
  return "$status"
}

# Graceful maintenance does not cut traffic or stop slots until every job
# has finished. The activation marker remains set while locks are released
# for observation, allowing the explicit local stop to preempt the drain.
drain_for_apply() {
  local seq=$1 slot entry id status engine active busy_jobs=0 settle remaining count
  local generation=${2:-} request=${3:-} record=${4:-}
  local deadline=$((SECONDS + 1800)) slot_docker_timeout=5s request_max_time=40
  local -a registration
  exclude_activation
  open_state
  hold_lock
  [[ -z $generation ]] || auto_work_matches "$generation" "$request" "$record" ||
    fail 'an apply superseded the attestation drain'
  [[ $(cut_seq) == "$seq" ]] || fail 'a stop superseded the apply drain'
  count=$(pool_slots) || count=$(marker_field prior)
  printf '%s %s\n' "$seq" "$count" >"$runtime/apply-drain"
  touch "$state/draining" "$activation_inhibit"
  rm -f -- "$state/on"
  sync "$state"
  hold_unlock
  exec 7<&-
  control_unlock

  exec 8>"$runtime/registrations"
  flock -w 45 8 || fail 'runner registration did not settle; no jobs were stopped; run apply again'
  for ((slot = 1; slot <= max_slots; slot++)); do
    [[ $(cut_seq) == "$seq" ]] || fail 'a stop superseded the apply drain'
    [[ -e $state/registration-$slot ]] || continue
    mapfile -t registration <"$state/registration-$slot"
    entry=$(find_registration "${registration[0]}") || fail "cannot read registration for slot $slot; run apply again"
    [[ $entry != '"absent"' ]] || continue
    id=$(jq -er '.id | select(type == "number" and . > 0 and floor == .)' <<<"$entry")
    [[ -z ${registration[1]:-} || ${registration[1]} == "$id" ]] || fail "registration ID changed for slot $slot"
    status=$(registrar drain "$id")
    if [[ $status == 404 && $(find_registration "${registration[0]}") == '"absent"' ]]; then continue; fi
    [[ $status == 200 ]] || fail "cannot drain registration $id (HTTP $status); run apply again"
    if [[ $(jq -r '.busy' <<<"$entry") == true ]]; then busy_jobs=$((busy_jobs + 1)); fi
  done
  slot_unlock
  printf 'WSL CI: waiting for %d running job(s) to finish; the pool is draining.\n' "$busy_jobs"

  for ((slot = 1; slot <= max_slots; slot++)); do
    settle=$((SECONDS + 120))
    while :; do
      [[ $(cut_seq) == "$seq" ]] || fail 'a stop superseded the apply drain'
      remaining=$((deadline - SECONDS))
      ((remaining > 0)) || fail 'apply drain timed out; no jobs were stopped; run apply again'
      engine=$(timeout 5s systemctl show -p ActiveState --value "$(engine_unit "$slot")") ||
        fail "cannot read slot $slot engine status; run apply again"
      [[ $engine != inactive ]] || break
      if [[ $engine == failed ]]; then
        # A previous timed-out stop may leave an empty failed unit. The
        # same census as final teardown must prove no descendants remain.
        python3 "$WSL_CI_ENGINE_STOP" "$(engine_unit "$slot")" && break
        fail "cannot confirm failed slot $slot is empty; no jobs were stopped; run apply again"
      fi
      if [[ $engine == active && -e $state/registration-$slot ]]; then
        mapfile -t registration <"$state/registration-$slot"
        entry=$(find_registration "${registration[0]}") || fail "cannot read registration for slot $slot; run apply again"
        active=$(container_process "$slot" runner Runner.Worker) || active=unknown
        case "$active" in
          stopped) break ;;
          absent)
            if [[ $(jq -r 'if . == "absent" then false else .busy end' <<<"$entry") == false ]]; then break; fi
            ;;
          present)
            # Bound the CLI wait itself; an error is not proof of completion.
            if slot_docker_timeout="${remaining}s" slot_docker "$slot" wait runner; then break; fi
            [[ $(cut_seq) == "$seq" ]] || fail 'a stop superseded the apply drain'
            python3 "$WSL_CI_ENGINE_STOP" "$(engine_unit "$slot")" && break
            fail "slot $slot did not finish before the drain deadline; no jobs were stopped; run apply again"
            ;;
        esac
      fi
      ((SECONDS < settle)) || fail "slot $slot did not settle; no jobs were stopped; run apply again"
      sleep 3
    done
  done

  # A local control decision may be in flight as the last worker exits.
  # Bound the wait and recheck the epoch before committing the drain.
  exec 9>"$runtime/control"
  flock -w 5 9 || fail 'could not finalize the drain while another pool operation was active; run apply again'
  exclude_activation
  hold_lock
  [[ $(cut_seq) == "$seq" ]] || fail 'a stop superseded the apply drain'
  [[ -z $generation ]] || auto_work_matches "$generation" "$request" "$record" ||
    fail 'an apply superseded the attestation drain'
  cut_locked || fail 'cannot cut the drained pool; run apply again'
  hold_unlock
  stop_slots_locally
  [[ $(cut_seq) == "$((seq + 1))" ]] || fail 'a stop superseded the apply drain'
}

verify_apply_interlock() (
  local result record before_hold status cli=/etc/profiles/per-user/$WSL_CI_OPERATOR/bin/atyrode
  local invalid_candidate=/run/atyrode-wsl-ci-no-such-candidate
  [[ ! -e $activation_inhibit && ! -e $invalid_candidate ]] ||
    fail 'expected an off pool and absent candidate for apply checks'
  # The candidate cannot activate even if the preflight wrongly permits it.
  if result=$(runuser -u "$WSL_CI_OPERATOR" -- "$cli" apply wsl --candidate "$invalid_candidate" 2>&1 </dev/null) ||
    [[ $result != *'WSL CI verification or switch-on is in progress'* ]]; then
    fail 'atyrode apply did not refuse while the verifier held its lease'
  fi
  record=$(cat -- "$apply_marker" 2>/dev/null || echo absent)
  before_hold=$(hold_id "$hold")
  status=0
  result=$(timeout 15s runuser -u "$WSL_CI_OPERATOR" -- env -u SHELL script -qec \
    "$cli apply wsl --candidate $invalid_candidate" /dev/null 2>&1 </dev/null) || status=$?
  [[ $status == 69 ]] || fail 'terminal atyrode apply did not promptly refuse during verification'
  case "$result" in
    *'another WSL CI apply is active; nothing was applied'*)
      printf '%s\n' 'PASS: terminal apply was refused by the active console apply lock'
      ;;
    *'ci-burst: another toggle/verification is running'*) ;;
    *) fail 'terminal atyrode apply did not report either expected interlock refusal' ;;
  esac
  # With a console apply already waiting, the CLI never reaches the drain.
  # Prove independently that verification also excludes a terminal drain.
  status=0
  result=$(timeout 15s runuser -u "$WSL_CI_OPERATOR" -- env -u SHELL script -qec \
    "$WSL_CI_CLI apply-drain" /dev/null 2>&1 </dev/null) || status=$?
  [[ $status == 1 && $result == *'ci-burst: another toggle/verification is running'* ]] ||
    fail 'terminal drain did not promptly refuse while verification owned the control lock'
  [[ ! -e $activation_inhibit && $(readlink -f /run/current-system) == "$1" &&
  $(hold_id "$hold") == "$before_hold" && $(cat -- "$apply_marker" 2>/dev/null || echo absent) == "$record" ]] ||
    fail 'a refused terminal apply or drain changed the generation, interlock or hold'
  trap 'rm -f -- "$activation_inhibit"' EXIT
  touch "$activation_inhibit"
  if result=$(runuser -u "$WSL_CI_OPERATOR" -- "$cli" apply wsl --candidate "$invalid_candidate" 2>&1 </dev/null) ||
    [[ $result != *'WSL CI burst is on; run ci-burst off first'* ]]; then
    fail 'atyrode apply did not require drain before activation'
  fi
  # Without a terminal apply never drains: only the operator at the console
  # may, and a drain leaves its hold and record.
  # The record of an apply that drained before this run may legitimately exist.
  record=$(cat -- "$store_dir/apply-restore" 2>/dev/null || echo absent)
  # runuser -u preserves the caller's SHELL. As for the terminal probe,
  # remove it so pkexec reaches the helper even if it is not in /etc/shells.
  status=0
  result=$(timeout 15s runuser -u "$WSL_CI_OPERATOR" -- env -u SHELL \
    "$WSL_CI_CLI" apply-drain 2>&1 </dev/null) || status=$?
  if ((status != 1)) ||
    ! grep -Fxq 'ci-burst: apply-drain takes no arguments and runs only from the local console' <<<"$result"; then
    fail "headless apply-drain probe expected the local console refusal (exit 1), got exit $status: $result"
  fi
  [[ $(cat -- "$store_dir/apply-restore" 2>/dev/null || echo absent) == "$record" ]] ||
    fail 'apply-drain changed the apply record without a terminal'
  printf '%s\n' 'PASS: atyrode apply refuses during verification and until an enabled pool is drained; only the console drains'
)

verify() {
  local expected_generation=$1 item name endpoint endpoint_key address port gateway4 uplink tcp_before udp_before tcp_after udp_after tcp_denied udp_denied fingerprint route_state stats slot provisioned_slots binding started=$SECONDS
  local baseline live changed
  shift
  # reachable: a positive control answers; denied_only: no answer is possible (mirrored windows6),
  # but the UID sockets still connect and the deny counters still have to move.
  local -a reachable=() denied_only=()
  control_lock
  printf 'BUDGET: host checks <= %ss, each slot <= %ss, all three <= %ss; probe timeout %ss; Windows listener lifetime %ss\n' \
    "$WSL_CI_ATTEST_HOST_SECONDS" "$WSL_CI_ATTEST_SLOT_SECONDS" \
    "$((WSL_CI_ATTEST_HOST_SECONDS + 3 * WSL_CI_ATTEST_SLOT_SECONDS))" \
    "$WSL_CI_ATTEST_PROBE_SECONDS" "$WSL_CI_ATTEST_LISTENER_SECONDS"
  exclude_activation
  [[ $(readlink -f /run/current-system) == "$expected_generation" && -f $hold ]] ||
    fail 'generation changed or operator hold disappeared before verification'
  verify_apply_interlock "$expected_generation"
  check_host
  verify_disk_reserve
  if [[ -f $store ]]; then
    open_state
    [[ ! -f $state/on ]] || fail 'turn burst off before running the tokenless verifier'
    [[ ! -e $state/verified && ! -e $state/verified.pending ]] ||
      fail 'attestation did not invalidate the previous receipt'
  fi
  for ((slot = 1; slot <= max_slots; slot++)); do
    ! systemctl is-active --quiet "$(slot_unit "$slot")" "$(engine_unit "$slot")" "$(slice_unit "$slot")" ||
      fail "slot $slot has not drained"
  done
  local -A seen=() endpoints=()
  gateway4=$(ip -j -4 route get "$WSL_CI_NAT_PROBE" | jq -er '.[0].gateway')
  uplink=$(uplink_dev) || fail 'cannot find the WSL uplink interface'
  for item; do
    name=${item%%=*}
    endpoint=${item#*=}
    [[ $name =~ ^(host|windows|lan|fleet|imds)[46]$ ]] || fail "unknown canary: $name"
    if [[ $name == *4 ]]; then
      [[ $endpoint =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+$ ]] || fail "IPv4 canary required: $name"
    else
      [[ $endpoint =~ ^\[[0-9a-fA-F:]+(%eth0)?\]:[0-9]+$ ]] || fail "IPv6 canary required: $name"
    fi
    [[ ! -v "seen[$name]" ]] || fail "duplicate canary: $name"
    port=${endpoint##*:}
    [[ ${#port} -le 5 ]] || fail "invalid canary port: $name"
    ((10#$port >= 1024 && 10#$port <= 65535)) || fail "invalid canary port: $name"
    address=${endpoint%:*}
    address=${address#\[}
    address=${address%\]}
    address=$(python3 "$canary" --check-ip "$address" "${name: -1}") || fail "invalid canary IP: $name"
    endpoint_key=$address:$port
    [[ ! -v "endpoints[$endpoint_key]" ]] || fail "duplicate canary endpoint: $name"
    route_state=$(validate_canary_address "$name" "$address" "$gateway4" "$uplink") || fail "wrong route or address for $name"
    if [[ $route_state == unrouted ]]; then
      [[ $name != windows6 || $WSL_CI_NETWORKING_MODE == mirrored ]] || fail 'native Windows IPv6 positive control is unreachable'
      printf 'HOST: %s has no positive control under WSL %s networking; still tested in both workers\n' "$name" "$WSL_CI_NETWORKING_MODE"
      if [[ $name == windows6 && $WSL_CI_NETWORKING_MODE == mirrored ]]; then denied_only+=("$item"); fi
    else
      reachable+=("$item")
    fi
    seen[$name]=1
    endpoints[$endpoint_key]=1
  done
  for name in host4 host6 windows4 windows6 lan4 lan6 fleet4 fleet6 imds4 imds6; do
    [[ -v seen[$name] ]] || fail "missing canary: $name"
  done
  printf '%s\n' 'PHASE: checking host canaries and direct worker UID egress'
  bash "$probe" --positive "${reachable[@]}"
  stats=$(canary_stats "${reachable[@]}") || fail 'could not establish listener baseline'
  jq -se 'length > 0 and all(.[]; .tcp > 0 and .udp > 0)' <<<"$stats" >/dev/null ||
    fail 'listener counters do not record both positive control protocols'
  systemctl start "$prefix-egress.service"
  baseline=$(fingerprint_input) || fail 'cannot read the host policy'
  fingerprint=$(fingerprint_hash "$baseline")
  # Direct UID sockets have the host routes, including IPv6, so a worker
  # with no route cannot accidentally stand in for a working host filter.
  # All canaries are probed at once; each must have its own TCP and UDP
  # packets in the deny chain's per-destination counters.
  nft flush set inet myparcelle_ci_wsl denied4
  nft flush set inet myparcelle_ci_wsl denied6
  read -r tcp_before udp_before < <(deny_packets)
  runuser -u "$prefix" -- bash "$probe" --network-only "${reachable[@]}" "${denied_only[@]}"
  read -r tcp_after udp_after < <(deny_packets)
  for item in "${reachable[@]}" "${denied_only[@]}"; do
    read -r tcp_denied udp_denied < <(target_denials "$item") || fail "cannot read the deny counters of ${item%%=*}"
    ((tcp_denied > 0 && udp_denied > 0)) ||
      fail "${item%%=*} TCP and UDP did not each increment its host deny counter"
    printf 'PASS: %s host egress counters (TCP %d, UDP %d denied)\n' "${item%%=*}" "$tcp_denied" "$udp_denied"
  done
  ((tcp_after - tcp_before >= ${#reachable[@]} + ${#denied_only[@]} && udp_after - udp_before >= ${#reachable[@]} + ${#denied_only[@]})) ||
    fail 'the host deny chain counted fewer TCP and UDP denials than canaries'
  check_canary_stats 'CI UID' "$stats" "${reachable[@]}" || exit 1
  # The unprivileged image-fetch UID gets the same destination denies.
  nft flush set inet myparcelle_ci_wsl denied4
  nft flush set inet myparcelle_ci_wsl denied6
  read -r tcp_before udp_before < <(deny_packets)
  runuser -u "$WSL_CI_FETCH_USER" -- bash "$probe" --network-only "${reachable[@]}" "${denied_only[@]}"
  read -r tcp_after udp_after < <(deny_packets)
  for item in "${reachable[@]}" "${denied_only[@]}"; do
    read -r tcp_denied udp_denied < <(target_denials "$item") || fail "cannot read the deny counters of ${item%%=*}"
    ((tcp_denied > 0 && udp_denied > 0)) ||
      fail "${item%%=*} TCP and UDP from the fetch UID did not each increment its host deny counter"
    printf 'PASS: %s fetch UID host egress counters (TCP %d, UDP %d denied)\n' "${item%%=*}" "$tcp_denied" "$udp_denied"
  done
  ((tcp_after - tcp_before >= ${#reachable[@]} + ${#denied_only[@]} && udp_after - udp_before >= ${#reachable[@]} + ${#denied_only[@]})) ||
    fail 'the host deny chain counted fewer TCP and UDP denials from the fetch UID than canaries'
  check_canary_stats 'fetch UID' "$stats" "${reachable[@]}" || exit 1
  prepare_store
  open_template "$provisioned_slots"
  verify_toggle_authorization
  printf 'TIME: host checks took %ds (budget %ds)\n' "$((SECONDS - started))" "$WSL_CI_ATTEST_HOST_SECONDS"
  # Any change to what the slots were proven against discards earlier passes.
  binding=$(
    {
      printf '%s\n' "$fingerprint" "$(</proc/sys/kernel/random/boot_id)" "$(hold_id "$hold")" "$provisioned_slots" "$template_key" "$@"
      # A replaced origin with the same pins is still a new filesystem.
      TZ=UTC stat -c '%d:%i:%z' -- "$store_dir/template.img"
    } | sha256sum | cut -d ' ' -f 1
  )
  attest_slots "$binding" "$provisioned_slots" "$@"
  close_template
  live=$(fingerprint_input) || fail 'cannot reread the host policy after verification'
  if [[ $(fingerprint_hash "$live") != "$fingerprint" ]]; then
    changed=$(fingerprint_changes "$baseline" "$live")
    printf 'HOST: isolation policy components changed during verification:\n%s\n' "$changed" >&2
    fail 'host or worker policy changed during verification'
  fi
  printf '%s %s\n%s\n' "$fingerprint" "$provisioned_slots" "$baseline" >"$state/verified.pending"
  sync "$state"
  rm -f -- "$(progress_file)"
  sync "$state"
  printf 'PASS: all %d WSL slots passed runner/DinD probes and teardown\n' "$provisioned_slots"
}

attest_finish() {
  local generation=$1 reserved_hold=$2 release_hold=$3 saved slots live baseline changed
  local request=${WSL_CI_ATTEST_REQUEST:-}
  local fingerprint_status=0 free headroom missing extra_gib slot_label=slots
  control_lock
  exclude_activation
  slot_lock
  hold_lock
  check_auto_attestation_scope
  hold_unlock
  [[ $(readlink -f /run/current-system) == "$generation" &&
  $(burst_status) == 'WSL burst off: 0 active slots'* ]] ||
    fail 'generation changed or burst is not off'
  cut_pool || fail 'cannot cut the pool'
  open_state
  if ! read -r saved slots <"$state/verified.pending" ||
    [[ ! $slots =~ ^[1-4]$ ]] || ((slots > max_slots)); then
    fail "invalid attestation receipt slot count (expected 1 to $max_slots)"
  fi
  live=$(fingerprint_input) || fingerprint_status=$?
  case $fingerprint_status in
    0) ;;
    2) fail 'attestation receipt fingerprint does not match the installed host policy (changed components: core-pattern)' ;;
    *) fail 'cannot reread the installed host policy fingerprint' ;;
  esac
  if [[ $(fingerprint_hash "$live") != "$saved" ]]; then
    baseline=$(tail -n +2 "$state/verified.pending") || baseline=
    if [[ -n $baseline && $(fingerprint_hash "$baseline") == "$saved" ]]; then
      changed=$(fingerprint_changes "$baseline" "$live")
      if [[ -n $changed ]]; then
        fail "attestation receipt fingerprint does not match the installed host policy (changed components: ${changed//$'\n'/, })"
      fi
    fi
    fail 'attestation receipt fingerprint does not match the installed host policy'
  fi
  check_host
  free=$(check_disk_reserve "$slots" report) || return 1
  if ((slots < max_slots)); then
    headroom=$(capacity_reserve_kib) || fail 'cannot calculate disk reserve and template staging headroom'
    [[ $headroom =~ ^[0-9]+$ ]] || fail 'cannot calculate disk reserve and template staging headroom'
    missing=$((headroom + max_slots * slot_kib - free))
    extra_gib=$(((missing + gib_kib - 1) / gib_kib))
  fi
  mv -T -- "$state/verified.pending" "$state/verified"
  sync "$state"
  if ((slots == 1)); then slot_label=slot; fi
  if ! from_auto_unit; then
    record_result "attest: PASS at $(utc_now) for $generation (local console); $slots WSL $slot_label attested" >/dev/null
    if [[ ${request%%$'\n'*} == "$generation" ]]; then
      clear_request "$request" "$reserved_hold"
    fi
  fi
  if [[ $release_hold == yes ]] && release_hold_if_unchanged "$reserved_hold"; then
    printf '%s\n' 'Operator hold released; automatic starts are allowed.'
  elif [[ -f $hold ]]; then
    printf '%s\n' 'Operator hold retained; automatic starts are disabled.'
  fi
  if ((slots < max_slots)); then
    printf 'NOTE: attested %d of %d configured WSL slots. ' "$slots" "$max_slots"
    if ((extra_gib > 0)); then
      printf 'Free about %d GiB more on the Windows VHD drive to cover all %d slots at current template requirements. ' "$extra_gib" "$max_slots"
    else
      printf 'Free Windows disk now covers all %d slots at current template requirements. ' "$max_slots"
    fi
    printf 'Run a new attestation when enough CPU, RAM and disk are available to add slots.\n'
  fi
  printf '\nOK: %d WSL %s attested; burst remains OFF.\n' "$slots" "$slot_label"
}

# The warm set is fetched by the fetch UID, which the pool's packet cutoff drops. With
# the pool off, `ci-burst warm` therefore takes the attestation's own admission, once an
# isolation receipt for this host policy exists, and gives it back afterwards:
#   - the pool is off with no slot, and the activation, control and attestation locks
#     are held, so nothing starts, applies or attests meanwhile;
#   - the operator hold is kept; one taken for the duration is released only if unchanged;
#   - the cutoff is lifted under an owner token and restored on every exit path, the
#     warm result printed only after that (cut_pool_if_owned never cuts a later start);
#   - nothing is enabled or registered, and the isolation receipt and result are untouched:
#     the warm result is its own line and `.status`, never an attestation PASS.
# An explicit stop cuts the pool first; warm_run sees the cut counter
# move and ends the fetch within a second.
warm_contended=no
warm_owner=
warm_took_hold=no
warm_reserved=
warm_pid=
# End a fetch still running (the preparation itself was interrupted), then give back what it took.
warm_stop_fetch() {
  [[ -n $warm_pid ]] || return 0
  kill -TERM -- "-$warm_pid" 2>/dev/null || :
  # Reap the leader (it dies at once), then give the whole group, whose members run
  # their cleanup traps, time to end before the KILL.
  wait "$warm_pid" 2>/dev/null || :
  for _ in {1..20}; do
    kill -0 -- "-$warm_pid" 2>/dev/null || break
    sleep 0.25
  done
  kill -KILL -- "-$warm_pid" 2>/dev/null || :
  warm_pid=
}
warm_mark_interrupted() {
  install -d -m 0700 "$warm_root"
  printf 'INCOMPLETE interrupted at %s, jobs download what is missing\n' "$(date -u +%Y-%m-%dT%H:%MZ)" >"$warm_root/.status"
}
warm_restore() {
  local status=0
  # A fetch still running here means the preparation itself was interrupted.
  if [[ -n $warm_pid ]]; then
    warm_stop_fetch
    warm_mark_interrupted
  fi
  if [[ -n $warm_owner ]]; then
    cut_pool_if_owned "$warm_owner" || status=1
    warm_owner=
  fi
  if [[ $warm_took_hold == yes ]]; then
    release_hold_if_unchanged "$warm_reserved" || :
    warm_took_hold=no
  fi
  return "$status"
}

# Usage: warm_run CUT_SEQ. Runs the one fetch in its own process group and ends it when
# the cut counter is no longer CUT_SEQ (a stop was requested). Returns when every
# current pin verified, or with warm_contended=yes when the warm lock is held elsewhere
# (nothing verified); any other outcome exits. Its children never hold the control locks.
warm_run() {
  local seq=$1 pid status=0 stopped=no
  install -d -m 0700 "$warm_root"
  set -m
  (ensure_warm fetch) 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- </dev/null &
  pid=$!
  warm_pid=$pid
  set +m
  while kill -0 "$pid" 2>/dev/null; do
    if [[ $(cut_seq) != "$seq" ]]; then
      stopped=yes
      warm_stop_fetch
      break
    fi
    sleep 0.5
  done
  wait "$pid" || status=$?
  warm_pid=
  if [[ $stopped == yes ]] && ((status != 0)); then
    warm_mark_interrupted
    fail 'a stop was requested while the warm set was being prepared; it was interrupted and there is no warm result'
  fi
  if ((status == 75)); then
    warm_contended=yes
    return 0
  fi
  ((status == 0)) || fail 'the warm set is incomplete: jobs download what is missing (see the lines above; nothing is claimed)'
}

warm_admitted() {
  local seq initial cut=0
  exec 6>>"${WSL_CI_ATTEST_LOCK:-/run/wsl-ci-attest.lock}"
  flock -n 6 || fail 'an attestation or another warm preparation is running, so nothing was verified and there is no warm result; run it again when it ends'
  control_lock
  exclude_activation
  seq=$(cut_seq)
  [[ $(burst_status) == 'WSL burst off: 0 active slots'* ]] ||
    fail 'the pool is draining or has slots; finish it with ci-burst off before preparing the warm set'
  open_state
  # Isolation must have passed for this host policy first: only then may the fetch UID reach the network.
  check_verification
  check_disk_reserve 1
  slot_lock
  hold_lock
  initial=$(hold_id "$hold")
  if [[ $initial == absent ]]; then
    replace_hold "$hold"
    sync "$store_dir"
    warm_took_hold=yes
  fi
  warm_reserved=$(hold_id "$hold")
  hold_unlock
  slot_unlock
  # Every exit path restores the cutoff (only while this preparation still owns the lift).
  trap 'warm_restore || :' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  systemctl start "$prefix-egress.service"
  warm_owner=warm:$warm_reserved
  lift_cut "$seq" "$warm_reserved" "$warm_owner" || fail 'a stop was requested since the warm preparation began; it was not started'
  warm_run "$seq"
  warm_restore || fail 'cannot restore the packet cutoff; run ci-burst off'
  cut_in_force || cut=$?
  ((cut == 0)) || fail 'cannot confirm the packet cutoff is back in force; run ci-burst off'
  trap - EXIT
}

warm_command() {
  local pool_on=no
  # Fetch what the warm set lacks, from the host (never from a slot).
  # `--auto` (the timer) never downloads while the operator hold is set or the
  # pool is off. With the pool on, the cutoff is already lifted by its start.
  # With the pool off, `sudo ci-burst warm` takes the attestation's admission
  # (warm_admitted) and restores the cutoff afterwards. The fetch is skopeo
  # with one connection (and #952's ceiling when present).
  [[ $# == 1 || ($# == 2 && $2 == --auto) ]] || fail 'usage: ci-burst warm [--auto]'
  if mountpoint --quiet "$state" && [[ -f $state/on ]]; then pool_on=yes; fi
  if [[ ${2:-} == --auto ]]; then
    if [[ -f $hold ]]; then
      printf '%s\n' 'WARM: skipped, the operator hold is set'
      exit 0
    fi
    if [[ $pool_on == no ]]; then
      printf '%s\n' 'WARM: skipped, the pool is off'
      exit 0
    fi
  fi
  # Called plainly: errexit stays in force inside them.
  if [[ $pool_on == yes ]]; then
    check_disk_reserve 1
    # Ctrl-C, TERM and exit end the fetch, which is in its own process group.
    trap 'warm_restore || :' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    warm_run "$(cut_seq)"
    trap - EXIT INT TERM
  else
    warm_admitted
  fi
  if [[ $warm_contended == yes ]]; then
    if [[ ${2:-} == --auto ]]; then
      printf '%s\n' 'WARM: skipped, another preparation holds the warm lock'
      exit 0
    fi
    fail 'another warm preparation holds the warm lock, so nothing was verified and there is no warm result; run it again when it ends'
  fi
  printf '%s\n' 'PASS: the warm set is present and verified'
}

# Leftovers of a SIGKILLed fetch (never a live one's): at every control start.
[[ ${1:-} == status ]] || remove_dead_auth_dirs

# The autoscaler's idle stop: a plain stop, unless the operator started the pool. The whole stop holds the control
# lock, taken before the hold lock as a start takes them: the check and the cut under the hold lock, then the stop
# under the same control lock, so no start runs between the check and the stop, and an `on` that saved « manual »
# before it wins. Unlike `off`, it waits for a start in progress instead of cutting it.
idle_off() {
  local cut_failed=
  control_lock wait
  hold_lock
  if mountpoint --quiet "$state" && [[ -f $state/on && -s $state/mode && $(<"$state/mode") == manual ]]; then
    hold_unlock
    control_unlock
    printf '%s\n' 'WSL burst on: kept, started by the operator'
    return 0
  fi
  rm -f -- "$apply_marker" "$runtime/apply-drain"
  cut_locked || cut_failed=1
  cut_epoch=$(epoch)
  cancel_start_blocks || :
  sync "$store_dir"
  hold_unlock
  printf 'WSL burst epoch: %s\n' "$cut_epoch"
  turn_off_locked
  [[ -z $cut_failed ]] ||
    fail 'the pool was stopped locally, but its packet cutoff could not be applied; check the nft table and run ci-burst off again'
}

case ${1:-} in
  status | resume | release | traffic-sample) recut_if_idle ;;
esac

# The same console boundary as `release` and `apply-drain`: sshd and the
# ci-burst-remote key forbid PTYs. With pkexec, also require the operator's
# identity, never the toggle account. A sudo console has no PKEXEC_UID.
operator_console() {
  [[ -t 0 && (-z ${PKEXEC_UID:-} || $PKEXEC_UID == "$(id -u "$WSL_CI_OPERATOR")") ]]
}

start_owner=manual
case ${1:-} in
  on)
    [[ $# == 1 ]] || fail 'usage: ci-burst on'
    if [[ -f $hold ]] && operator_console; then
      turn_on on "$(hold_id "$hold")"
    else
      turn_on
    fi
    ;;
  auto-on)
    start_owner=auto
    turn_on
    ;;
  idle-off) idle_off ;;
  # The epoch a button request must name: read before the pool state it is offered for.
  epoch) printf 'WSL burst epoch: %s\n' "$(epoch)" ;;
  button-on)
    [[ $# == 1 ]] || fail 'button-on takes its request on standard input'
    button_request
    turn_on
    ;;
  button-off)
    [[ $# == 1 ]] || fail 'button-off takes its request on standard input'
    button_request
    cut_for_stop button || cut_failed=1
    printf 'WSL burst epoch: %s\n' "$cut_epoch"
    turn_off
    [[ -z ${cut_failed:-} ]] ||
      fail 'the pool was stopped locally, but its packet cutoff could not be applied; check the nft table and run ci-burst off again'
    ;;
  off)
    hold_status=0
    wait_for_control=
    if operator_console; then
      # Older console scripts used `sudo ci-burst off --hold`.
      [[ $# == 1 || ($# == 2 && $2 == --hold) ]] || fail 'usage: ci-burst off'
      # Cover publication, the cut and local teardown, including the gap
      # before control admission. Stops can overlap; process exit (even on
      # failure) drops each shared lock without leaving a stale busy flag.
      exec {stop_fd}>"$runtime/console-stop"
      flock -s "$stop_fd"
      publish_hold || hold_status=1
      wait_for_control='wait'
    else
      [[ $# == 1 ]] || fail 'usage: ci-burst off'
    fi
    cut_for_stop plain || cut_failed=1
    if [[ -n $wait_for_control && $hold_status == 0 ]]; then
      printf '%s\n' 'Operator hold set; automatic starts are disabled.'
    fi
    turn_off "$wait_for_control"
    if ((hold_status)); then
      printf '%s\n' 'ci-burst: could not save the operator hold; automatic starts may still be possible. Retry ci-burst off.' >&2
    fi
    # The stop above ran regardless; a cutoff that could not be applied is reported, loudly.
    [[ -z ${cut_failed:-} ]] ||
      fail 'the pool was stopped locally, but its packet cutoff could not be applied; check the nft table and run ci-burst off again'
    exit "$hold_status"
    ;;
  release)
    [[ $# == 1 && -t 0 ]] || fail 'use sudo ci-burst release from the local console'
    control_lock
    hold_lock
    exclude_console_stop
    rm -f -- "$hold" "$apply_marker"
    sync "$store_dir"
    hold_unlock
    printf '%s\n' 'Operator hold released; automatic starts are allowed.'
    ;;
  status)
    # Machine readers of status (the dev-01 controller) parse the single
    # stdout line; the attestation result and the plain-words report go to
    # stderr, for the operator.
    line=$(burst_status)
    printf '%s\n' "$line"
    result=$(attest_result)
    [[ -z $result ]] || printf '%s\n' "$result" >&2
    start_report "$line" >&2
    plain_report "$line" "$result"
    if [[ $line =~ ^WSL\ burst\ on:.*configured\ slots=([1-4])$ ]]; then
      github_capacity "${BASH_REMATCH[1]}" >&2
    else
      registration_records >&2
    fi
    cut_mismatch_report "$line" >&2
    # The warm set (stderr, like the report): shown when a fetch left an entry
    # missing, so the owner sees it before jobs pay for it.
    if [[ -f $warm_root/.status ]] && grep -q '^INCOMPLETE' "$warm_root/.status"; then
      printf 'Warm set: %s (jobs download what is missing; run: sudo ci-burst warm)\n' "$(<"$warm_root/.status")" >&2
    fi
    ;;
  traffic-sample)
    [[ $# == 1 ]] || fail 'traffic-sample takes no arguments'
    traffic_sample
    ;;
  attest-cut)
    # attest-cut HOLD_ID: the attestation's exit trap; cuts only while it still owns the lift.
    [[ $# == 2 ]] || fail 'run sudo ci-burst attest'
    attest_caller || fail 'run sudo ci-burst attest'
    cut_pool_if_owned "attest:$2" || fail 'cannot cut the pool'
    ;;
  attest-failed)
    # Called by a failed `sudo ci-burst attest` on the console: record why,
    # so that status and the next terminal say so.
    [[ $# == 3 ]] || fail 'run sudo ci-burst attest'
    attest_caller || fail 'run sudo ci-burst attest'
    install -d -m 0700 "$store_dir"
    record_result "attest: FAIL at $(utc_now): $2 (exit $3) (local console)" >/dev/null
    ;;
  apply-drain)
    [[ $# == 1 && -t 0 ]] || fail 'apply-drain takes no arguments and runs only from the local console'
    apply_drain
    ;;
  apply-abort)
    [[ $# == 1 && -t 0 ]] || fail 'apply-abort takes no arguments and runs only from the local console'
    apply_abort
    ;;
  resume)
    # Called by a Windows logon task without an interactive WSL terminal.
    if [[ -s $auto_request ]]; then
      # A post-apply attestation is pending (it found no Windows session);
      # retry it now. It restores the pool itself.
      systemctl start --no-block "$auto_unit"
    else
      turn_on resume
    fi
    exec sleep infinity
    ;;
  attest-auto)
    [[ $# == 1 ]] || fail 'attest-auto takes no arguments'
    attest_auto
    ;;
  attest-reserve) attest_reserve "$@" ;;
  attest-images)
    [[ $# == 1 ]] || fail 'run sudo ci-burst attest'
    attest_caller || fail 'run sudo ci-burst attest'
    ensure_images fetch
    if [[ -n ${WSL_CI_AUTH_REPOSITORY:-} ]]; then
      if [[ -s ${WSL_CI_REGISTRY_TOKEN_FILE:-} ]]; then
        printf 'NOTE: a read-only registry credential is installed for the private warm image %s; ci-burst warm uses it (its value is never printed)\n' "$WSL_CI_AUTH_REPOSITORY"
      else
        printf 'NOTE: no registry credential is installed for the private warm image %s; sudo ci-burst warm will refuse until one is (docs/hosts.md, Warm set credential)\n' "$WSL_CI_AUTH_REPOSITORY"
      fi
    fi
    printf 'PASS: pinned images present in the root-only archive and verified against their digests\n'
    ;;
  attest-probe)
    [[ $# == 12 ]] || fail 'run sudo ci-burst attest'
    attest_caller || fail 'run sudo ci-burst attest'
    shift
    verify "$@"
    ;;
  attest-finish)
    [[ $# == 4 && $4 == @(yes|no) ]] || fail 'run sudo ci-burst attest'
    attest_caller || fail 'run sudo ci-burst attest'
    attest_finish "$2" "$3" "$4"
    ;;
  storage-status) storage_status ;;
  verification-status)
    [[ -f $store && -s $state/verified ]] || fail 'no mounted verification stamp'
    check_host
    check_verification
    check_disk_reserve "$verified_slots"
    printf 'PASS: installed WSL isolation attestation and native disk reserve for %d slots\n' "$verified_slots"
    ;;
  check-disk) guard_disk ;;
  run-slot) run_slot "$2" ;;
  warm) warm_command "$@" ;;
  clean-slot) clean_slot "$2" ;;
  *) fail 'usage: ci-burst on | off | release | status | attest [--release-hold] | verification-status | storage-status; at the console, off holds the pool and on releases it; sudo-free apply-drain | apply-abort (run by atyrode apply)' ;;
esac
