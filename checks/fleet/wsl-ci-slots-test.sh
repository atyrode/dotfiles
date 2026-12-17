# shellcheck shell=bash
# Drives every failure branch of the slot attestation orchestrator
# (modules/nixos/myparcelle-ci-wsl-slots.sh) under `set -euo pipefail`, with
# fake docker/systemctl/mountpoint and the real image-archive verifier. Each
# numbered external step is made to fail once; a failing run must print the
# DIAG block, then its cleanup line, then the FAIL line, in that order, and
# never an unbound variable. Also checks resumption and its invalidation.
# Usage: wsl-ci-slots-test.sh SLOTS_LIB SLOT_REPORT_LIB HOLD_LIB IMAGES_PY FAKE_SH CONTROL_SH RESIZE_LIB
set -euo pipefail
slots_lib=$1 hold_lib=$3 images_py=$4 fake=$5 control=$6 resize_lib=$7
root=$(mktemp -d)
trap 'chmod -R u+w -- "$root"; rm -rf -- "$root"' EXIT
mkdir -p "$root/bin" "$root/archive"
for tool in docker systemctl mountpoint storage; do
  printf '#!%s\nexec %s %s %s "$@"\n' "$(command -v bash)" "$(command -v bash)" "$fake" "$tool" >"$root/bin/$tool"
  chmod +x "$root/bin/$tool"
done

# Synthetic pinned images: a plain manifest (runner) and an index (dind).
read -r runner_pin dind_pin runner_manifest dind_manifest <<<"$(
  python3 - "$root/archive" "$root" <<'EOF'
import gzip, hashlib, io, json, os, sys, tarfile
root, images = sys.argv[1:3]
blobs = os.path.join(root, "blobs", "sha256")
os.makedirs(blobs)
def put(data):
    d = "sha256:" + hashlib.sha256(data).hexdigest()
    open(os.path.join(blobs, d[7:]), "wb").write(data)
    return d, len(data)
def image(name):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w") as t:
        info = tarfile.TarInfo(name); data = name.encode(); info.size = len(data)
        t.addfile(info, io.BytesIO(data))
    diff = "sha256:" + hashlib.sha256(raw.getvalue()).hexdigest()
    layer, layer_size = put(gzip.compress(raw.getvalue(), mtime=0))
    config, config_size = put(json.dumps({"os": "linux", "architecture": "amd64",
        "rootfs": {"type": "layers", "diff_ids": [diff]}}).encode())
    manifest = {"schemaVersion": 2, "mediaType": "application/vnd.docker.distribution.manifest.v2+json",
        "config": {"mediaType": "application/vnd.docker.container.image.v1+json", "digest": config, "size": config_size},
        "layers": [{"mediaType": "application/vnd.docker.image.rootfs.diff.tar.gzip", "digest": layer, "size": layer_size}]}
    m, m_size = put(json.dumps(manifest).encode())
    return m, m_size, config, json.dumps([diff], separators=(",", ":"))
rm, _, rc, rl = image("runner")
dm, dm_size, dc, dl = image("dind")
index = {"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json", "manifests": [
    {"mediaType": "application/vnd.docker.distribution.manifest.v2+json", "digest": dm, "size": dm_size,
     "platform": {"os": "linux", "architecture": "amd64"}}]}
di, _ = put(json.dumps(index).encode())
open(os.path.join(images, "outer.map"), "w").write(f"{rm} {rl}\n{dm} {dl}\n")
open(os.path.join(images, "nested.map"), "w").write(f"{rc} {rl}\n")
print(rm, di, rm, dm)
EOF
)"

# Controller globals the library expects.
prefix=wsltest
store_dir=$root/store
state=$store_dir/control
images_root=$store_dir/images
store=$store_dir/jobs.img
runtime=$root/run
storage=$root/bin/storage
hold=$store_dir/operator-hold
probe=$root/probe
registrar_key=$root/registrar-key
engine_uid=941 subid_start=265536 subid_end=331071 core_pattern=none
# Tiny synthetic extents; only the real rehearsal reserves GiBs.
control_kib=64 slot_kib=1024 reserve_kib=1024 gib_kib=1048576
runner_image=ghcr.io/test/runner@$runner_pin
dind_image=docker:28-dind@$dind_pin
export WSL_CI_IMAGES=$images_py WSL_CI_ATTEST_HOST_SECONDS=240 WSL_CI_ATTEST_SLOT_SECONDS=420 WSL_CI_SKOPEO_POLICY=/dev/null
export WSL_CI_SEED_HEADROOM_GIB=2
export WSL_CI_SLOTS=$slots_lib FAKE_ORIGIN=$store_dir/template.img
export WSL_CI_ENGINE_STOP=$root/engine-stop.py
cat >"$WSL_CI_ENGINE_STOP" <<'PY'
import os, sys
from pathlib import Path
slot = sys.argv[1].split("@")[1].removesuffix(".service")
state = Path(os.environ["FAKE_STATE"])
if (state / f"{slot}.active").exists():
    sys.exit(1)
if slot == "template" and (state / "template.outer.loaded").exists():
    sys.exit(int(os.environ.get("FAKE_BUILDER_RECEIPT", "0")))
PY
mkdir -p "$state" "$runtime" "$images_root"
: >"$probe"
for pin in "$runner_pin" "$dind_pin"; do cp -r "$root/archive" "$images_root/${pin#sha256:}"; done

harness() {
  # shellcheck source=modules/nixos/myparcelle-ci-wsl-hold.sh
  source "$hold_lib"
  # shellcheck source=modules/nixos/myparcelle-ci-wsl-slots.sh
  source "$slots_lib"
  fail() {
    printf 'ci-burst: %s\n' "$*" >&2
    exit 1
  }
  # Host inspections are exercised on a real engine by the VM rehearsal.
  # Here each one is a numbered step that can fail like any other.
  inject() { bash "$fake" inject "$@"; }
  check_disk_reserve() { inject reserve "$1"; }
  df() {
    if [[ ${!#} == /var/lib/"$prefix"-engine-* ]]; then
      printf 'Avail\n %s\n' "${FAKE_SEED_FREE_KIB:-$((2 * gib_kib))}"
    else
      command df "$@"
    fi
  }
  sleep() { :; }
  slot_report() { printf 'DIAG slot %s: test snapshot\n' "$1"; }
  slot_residue() { return 1; }
  verify_worker_resources() { inject resources || fail 'engine cgroup missing'; }
  verify_core_suppression() { inject core || fail 'a crash changed the host coredump directory'; }
  container_process() { if inject process; then echo present; else echo absent; fi; }
  check_canary_stats() { inject canary; }
  stats='{}'
  reachable=(host4=127.0.0.1:1)
  open_template "$2"
  attest_slots "$1" "$2" host4=127.0.0.1:1
  close_template
}

die() {
  cat "$root/out" >&2
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

run() {
  # Usage: run FAIL_AT BINDING SLOTS [env...]; prints status, output in $root/out.
  local at=$1 binding=$2 slots=$3 status=0
  shift 3
  rm -f "$root/fake"/* 2>/dev/null || :
  mkdir -p "$root/fake"
  cp "$root/outer.map" "$root/nested.map" "$root/fake/"
  env "$@" FAKE_STATE="$root/fake" FAKE_FAIL_AT="$at" PATH="$root/bin:$PATH" \
    bash -euo pipefail -c "$(declare -f harness); $(declare -p prefix store_dir state runtime storage images_root store hold probe registrar_key \
      engine_uid subid_start subid_end core_pattern control_kib slot_kib reserve_kib gib_kib runner_image dind_image hold_lib slots_lib fake); harness $binding $slots" \
    >"$root/out" 2>&1 || status=$?
  printf '%s\n' "$status"
}

# A clean pass establishes the number of steps. Every slot runs the same
# code, so walk each step of one slot; resumption below covers slots 2-3.
rm -f "$state/attest-progress"
status=$(run 0 clean 3)
[[ $status == 0 && $(grep -c '^PASS: slot [123] fresh restart has no prior worker data$' "$root/out") == 3 ]] ||
  die 'clean three-slot run'
[[ $(grep -c ' inject reserve 4$' "$root/fake/calls") == 1 &&
$(grep -c ' storage publish template$' "$root/fake/calls") == 1 &&
$(grep -c 'engine-template/docker.sock load --quiet$' "$root/fake/calls") == 2 &&
$(grep -Ec 'engine-[123]/docker.sock load ' "$root/fake/calls") == 0 ]] ||
  die 'the two outer images were not loaded exclusively into one builder'
for slot in 1 2 3; do
  grep -Fxq "PASS: slot $slot seeded verified image into fresh DinD" "$root/out" || die "missing nested verifier for slot $slot"
  [[ $(grep -Ec "^METRIC: slot $slot recycle_seconds=[0-9]+$" "$root/out") == 1 ]] || die "missing recycle measurement for slot $slot"
done
# Phase 1 runs all three slots at once, and no slot probes before every
# slot is prepared: the canary traffic of one slot is never concurrent with
# another's, so a hit stays attributable.
grep -q '^TIME: 3 slots prepared in ' "$root/out" || die 'slots were not prepared together'
awk '
  / systemctl start wsltest-engine@[123]\.service/ { if (!($4 in started)) { started[$4] = 1; starts++ } }
  /--checkout/ && !probed { probed = 1; if (starts != 3) bad = 1 }
  END { exit bad || !probed }
' "$root/fake/calls" || die 'a slot probed before all three were prepared'
echo 'PASS: three slots are prepared at once and probed one after another'

status=$(run 0 seed-headroom 1 FAKE_SEED_FREE_KIB=$((2 * gib_kib - 1)))
if [[ $status == 0 ]] || ! grep -Fq 'slot 1 needs 2 GiB free after seeding DinD' "$root/out" ||
  grep -Fq -- '--checkout' "$root/fake/calls"; then
  die 'a seeded slot without usable headroom reached the job probe'
fi
echo 'PASS: insufficient headroom after loading the runner blocks attestation before probing'

# Exercise admission with the builder's actual receipt and three allocated COW
# extents. Only host measurements and system boundaries are faked.
# shellcheck disable=SC2329 # The sourced controller invokes these test seams.
check_admission() {
  local PATH=$PATH store_dir runtime state store hold
  local activation_inhibit activation_lease apply_marker registrar_key guest_free native_free provisioned_slots
  local storage=$storage loop_inventory simulate_tail=no gib_kib=1024
  # shellcheck disable=SC2034 # Read by the sourced controller.
  local max_slots=3
  # shellcheck disable=SC2034 # Read by the sourced turn_on: the console's `on`, as the script's own dispatch sets it.
  local start_owner=manual
  local fixture_generation=/nix/store/aaaa-nixos-system-wsl-test baseline fixture_policy saved bad_count disk
  # shellcheck source=modules/nixos/myparcelle-ci-wsl-store-resize.sh
  source "$resize_lib"
  loop_inventory="0 $((control_kib * 1024))"
  losetup() {
    [[ $* == "--list --raw --noheadings --output OFFSET,SIZELIMIT --associated $store" ]] || return 1
    printf '%s\n' "$loop_inventory"
  }
  resize_fixture() {
    wsl_slot_store_resize "$1" "$store" "$((control_kib * 1024))" "$((slot_kib * 1024))" "$2"
  }
  export PATH="$root/bin:$PATH"
  # shellcheck source=modules/nixos/myparcelle-ci-wsl-slots.sh
  source "$slots_lib"
  # shellcheck disable=SC1090
  source <(awk '/^(fail|prepare_store|store_capacity|capacity_reserve_kib|capacity_slots|check_disk_reserve|verify_disk_reserve|control_lock|exclude_activation|exclude_console_stop|cut_seq|slot_lock|slot_unlock|control_unlock|hold_lock|hold_unlock|start_cancelled|fingerprint_hash|fingerprint_changes|verification_refused|check_verification|attest_finish)\(\) \{/,/^}/;/^turn_on\(\) \(/,/^\)/' "$control")
  store_dir=$root/admission/store runtime=$root/admission/run
  state=$store_dir/control store=$store_dir/jobs.img hold=$store_dir/operator-hold
  activation_inhibit=$runtime/inhibit activation_lease=$runtime/lease registrar_key=$runtime/registrar-key
  # shellcheck disable=SC2034 # Read by the dynamically sourced turn_on.
  apply_marker=$runtime/apply-restore
  mkdir -p "$state" "$runtime"
  cp "$root/run/template" "$runtime/"
  cp "$FAKE_ORIGIN" "$store_dir/template.img"
  fallocate -l "$(((control_kib + 3 * slot_kib) * 1024))" "$store"
  : >"$activation_lease"
  echo fixture >"$registrar_key"
  # shellcheck disable=SC2034 # Read by the sourced controller.
  WSL_CI_PREVIOUS_DISK_GIB=16 WSL_CI_LEGACY_SINGLE_DISK_GIB=13
  df() {
    [[ ${!#} == "$store_dir" ]] || return 1
    if [[ $simulate_tail == yes ]]; then
      local logical blocks
      read -r logical blocks < <(stat -c '%s %b' -- "$store")
      printf 'Avail\n%8d\n' "$((guest_free - (blocks * 512 - logical) / 1024))"
      return
    fi
    printf 'Avail\n%8d\n' "$guest_free"
  }
  windows_disk() {
    [[ $native_free != unavailable ]] || return 1
    printf '%s\n' "$native_free"
  }
  # The interop entry is present here; checks/fleet/wsl-ci-stop-test.sh covers its loss.
  restore_interop() { :; }
  cpu_memory_slots() { echo 3; }
  open_state() { :; }
  check_host() { :; }
  fingerprint_input() { printf '%s\n' "$fixture_policy"; }
  check_auto_attestation_scope() { :; }
  cut_pool() { :; }
  from_auto_unit() { return 0; }
  burst_status() { echo 'WSL burst off: 0 active slots; operator hold=no; configured slots=0'; }
  readlink() {
    if [[ $* == '-f /run/current-system' ]]; then printf '%s\n' "$fixture_generation"; else command readlink "$@"; fi
  }
  lift_cut() { :; }
  systemctl() {
    if [[ $* != "start $prefix-egress.service" ]]; then printf '%s\n' "$*" >>"$runtime/starts"; fi
  }

  baseline=$(printf 'kernel %064d\ntools %064d\n' 0 0)
  fixture_policy=$baseline
  saved=$(fingerprint_hash "$baseline")
  printf '%s 3\n%s\n' "$saved" "$baseline" >"$state/verified"

  native_free=$((reserve_kib + slot_kib))
  (verify_disk_reserve) >"$root/out" 2>&1 || die 'disk verifier rejected the exact native reserve plus one slot'
  if (
    check_disk_reserve() { :; }
    verify_disk_reserve
  ) >"$root/out" 2>&1 || ! grep -Fq 'failed-measurement guard did not close' "$root/out"; then
    die 'disk verifier passed despite a fail-open admission guard'
  fi

  guest_free=$reserve_kib
  native_free=$((reserve_kib + 3 * slot_kib))
  (turn_on)
  [[ $(<"$state/on") == 3 ]] || die 'current template double-charged staging or allocated job extents'

  rm -- "$activation_inhibit" "$runtime/template"
  storage=resize_fixture
  guest_free=$((reserve_kib + slot_kib))
  (turn_on resume)
  [[ $(<"$state/on") == 2 ]] || die 'resume did not reserve one native staging extent'
  provisioned_slots=0
  prepare_store
  [[ $provisioned_slots == 2 ]] || die 'attestation disagrees with stale-template admission'

  rm -- "$state/on" "$activation_inhibit" "$runtime/starts" "$state/verified"
  for bad_count in 0 4; do
    printf '%s %s\n%s\n' "$saved" "$bad_count" "$baseline" >"$state/verified.pending"
    if (attest_finish "$fixture_generation" absent no) >"$root/out" 2>&1 ||
      ! grep -Fq 'invalid attestation receipt slot count' "$root/out" || [[ -e $state/verified ]]; then
      die "attest-finish accepted $bad_count slots or omitted the slot-count diagnosis"
    fi
  done
  printf '%s %s\n%s\n' "$saved" "$provisioned_slots" "$baseline" >"$state/verified.pending"
  fixture_policy=$(printf 'kernel %064d\ntools %064d\n' 1 0)
  if (attest_finish "$fixture_generation" absent no) >"$root/out" 2>&1 ||
    ! grep -Fq 'fingerprint does not match the installed host policy (changed components: kernel)' "$root/out" ||
    [[ -e $state/verified ]]; then
    die 'attest-finish accepted a stale fingerprint or omitted the changed component'
  fi
  fixture_policy=$baseline
  (
    local original_native=$native_free
    for disk in unavailable "$((reserve_kib + provisioned_slots * slot_kib - 1))"; do
      native_free=$disk
      if (attest_finish "$fixture_generation" absent no) >"$root/out" 2>&1 ||
        ! grep -Fq 'Windows VHD drive cannot cover 2 full job slices' "$root/out" || [[ -e $state/verified ]]; then
        die 'attest-finish did not use the verified native disk guard'
      fi
    done
    native_free=$original_native
    capacity_reserve_kib() { return 1; }
    release_hold_if_unchanged() { rm -- "$hold"; }
    touch "$hold"
    if (attest_finish "$fixture_generation" absent yes) >"$root/out" 2>&1 ||
      [[ -e $state/verified || ! -e $state/verified.pending || ! -e $hold ]]; then
      die 'failed disk guidance published the receipt or cleared the hold'
    fi
    rm -- "$hold"
  )
  (attest_finish "$fixture_generation" absent no) >"$root/out" 2>&1 || die 'attest-finish rejected two proven slots'
  grep -Fxq 'OK: 2 WSL slots attested; burst remains OFF.' "$root/out" &&
    grep -Eq '^NOTE: attested 2 of 3 .*Free about 1 GiB more' "$root/out" &&
    [[ ! -e $state/verified.pending && ! -e $state/on ]] || die 'two-slot receipt did not finish with usable capacity guidance'

  # With more Windows space, admission has the resources and extents for
  # three slots, but only two passed attestation.
  native_free=$((reserve_kib + 4 * slot_kib))
  (turn_on)
  if [[ $(<"$state/on") != 2 ]] ||
    ! grep -Fxq 'start wsltest-slot@1.service' "$runtime/starts" ||
    ! grep -Fxq 'start wsltest-slot@2.service' "$runtime/starts" ||
    grep -Fxq 'start wsltest-slot@3.service' "$runtime/starts"; then
    die 'freeing disk let admission exceed the verified count or start too few slots'
  fi

  rm -- "$state/on" "$activation_inhibit" "$runtime/starts"
  guest_free=$((reserve_kib + slot_kib - 1))
  native_free=$((reserve_kib + 4 * slot_kib))
  if (turn_on) || (prepare_store); then die 'allocated job extents hid a guest staging shortage'; fi
  [[ ! -e $state/on && ! -e $activation_inhibit && ! -e $runtime/starts ]] ||
    die 'insufficient guest staging space partially enabled the pool'

  (
    capacity_reserve_kib() { return 1; }
    guest_free=$((reserve_kib + 4 * slot_kib))
    if (turn_on) || (prepare_store); then die 'failed headroom calculation did not block start and provisioning'; fi
    [[ ! -e $state/on && ! -e $activation_inhibit && ! -e $runtime/starts ]] ||
      die 'failed headroom calculation partially enabled the pool'
  )

  # Scale real 13/16/22 GiB layouts to MiB. The old 16 GiB extent count
  # may exceed the new admission count without making the store unusable.
  local slot_kib=$((22 * gib_kib))
  guest_free=$((reserve_kib + 4 * slot_kib))
  local legacy_payload
  for legacy_payload in 13 48; do
    rm -- "$store"
    fallocate -l "$(((control_kib + legacy_payload * gib_kib) * 1024))" "$store"
    printf 'control receipt' | dd of="$store" conv=notrunc status=none
    native_free=$((reserve_kib + 3 * slot_kib))
    prepare_store
    [[ $provisioned_slots == 2 && $(store_capacity) == 2 && $(head -c 15 "$store") == 'control receipt' ]] ||
      die 'older store did not resize in place for two newly sized slots'
  done
  # A worker loop or unbounded offset-zero loop must block the real resize
  # branch without modifying bytes or allocation.
  local old_size before bounded_loop=$loop_inventory worker_loop
  old_size=$(((control_kib + 16 * gib_kib) * 1024))
  rm -- "$store"
  fallocate -l "$old_size" "$store"
  printf 'control receipt' | dd of="$store" conv=notrunc status=none
  worker_loop=$(printf '%d %d' "$((control_kib * 1024))" "$((16 * gib_kib * 1024))")
  store_signature() {
    stat -c '%s %b' -- "$store"
    sha256sum -- "$store"
  }
  before=$(store_signature)
  for loop_inventory in "$bounded_loop"$'\n'"$worker_loop" "0 0"; do
    if resize_fixture resize 2; then die 'resize accepted an attached non-control loop'; fi
    [[ $(store_signature) == "$before" ]] || die 'refused resize changed the store'
  done
  loop_inventory=$bounded_loop

  # A killed resize reserved a tail but did not change EOF. With the tail
  # present df cannot fund even staging; production preparation must free it.
  fallocate --keep-size --offset "$old_size" --length "$((34 * gib_kib * 1024))" -- "$store"
  if [[ $(stat -c %s -- "$store") != "$old_size" ]] || (($(stat -c %b -- "$store") * 512 <= old_size)); then
    die 'interrupted resize fixture did not reserve a tail'
  fi
  simulate_tail=yes
  guest_free=$((40 * gib_kib))
  native_free=$((reserve_kib + 2 * slot_kib))
  prepare_store
  [[ $provisioned_slots == 1 && $(store_capacity) == 1 && $(head -c 15 "$store") == 'control receipt' ]] ||
    die 'interrupted reservation prevented retry or lost control data'
  # st_blocks may include extent metadata or rounded allocations. A second
  # truncate to the same size must not release any further blocks.
  local retried_blocks
  retried_blocks=$(stat -c %b -- "$store")
  truncate --size="$(stat -c %s -- "$store")" -- "$store"
  sync "$store"
  (($(stat -c %b -- "$store") >= retried_blocks)) || die 'retry retained a reservation beyond the new EOF'
}
(check_admission)
echo 'PASS: start, resume and provisioning budget staging only for a stale template without charging guest job blocks twice'

# A snapshot missing a required image fails in-place, even though its
# archive is present: the job cannot silently repair or bypass the origin.
cp "$FAKE_ORIGIN" "$root/good-origin"
printf '1\n' >"$FAKE_ORIGIN"
status=$(run 0 incomplete 1)
{ [[ $status != 0 ]] && grep -q '^FAIL: slot 1 did not pass' "$root/out" &&
  ! grep -Eq 'engine-1/docker.sock load | storage publish template$' "$root/fake/calls"; } || die 'incomplete snapshot accepted or repaired'
cp "$root/good-origin" "$FAKE_ORIGIN"

# The next boot loses its receipt. A failed publication cannot authorize a
# snapshot of the old origin; a retry builds once, then starts the worker.
rm -f -- "$runtime/template"
: >"$store_dir/template.next" # staging blocks left by a killed builder
status=$(run 0 reboot 1 FAKE_FAIL_MATCH='storage publish template')
{ [[ $status != 0 && ! -e $runtime/template && ! -e $store_dir/template.next ]] &&
  grep -q ' storage publish template$' "$root/fake/calls" && ! grep -Eq 'systemctl start wsltest-engine@[123]' "$root/fake/calls"; } ||
  die 'failed builder admitted a slot after the boot receipt was lost'
for fault in FAKE_STUCK_STAGE=1 FAKE_BUILDER_RECEIPT=1 FAKE_BUILDER_RECEIPT=2; do
  status=$(run 0 reboot 1 "$fault")
  { [[ $status != 0 && ! -e $runtime/template && -f $store_dir/template.next ]] &&
    cmp -s "$root/good-origin" "$FAKE_ORIGIN" &&
    ! grep -Eq ' storage publish template$|systemctl start wsltest-engine@[123]' "$root/fake/calls"; } ||
    die "$fault allowed unlink, publication or worker admission before builder teardown"
done
echo 'PASS: a pinned staging loop or unconfirmed builder cgroup preserves staging and the sealed generation'
status=$(run 0 reboot 1)
[[ $status == 0 && $(grep -c ' storage publish template$' "$root/fake/calls") == 1 ]] || die 'boot did not rebuild the template'
status=$(run 0 leaked 1 FAKE_LEAK_WORK=1)
{ [[ $status != 0 ]] && grep -q 'prior job write survived into a fresh snapshot' "$root/out"; } || die 'a leaked work volume escaped the restart check'
status=$(run 0 leaked-image 1 FAKE_LEAK_NESTED=1)
{ [[ $status != 0 ]] && grep -q 'fresh DinD holds unexpected images' "$root/out"; } || die 'a previous job image escaped the restart check'
echo 'PASS: boot requires a sealed template; a sentinel or nested image surviving into the next snapshot fails attestation'
rm -f "$state/attest-progress"
status=$(run 0 clean 1)
{ [[ $status == 0 ]] && ! grep -q 'engine-template' "$root/fake/calls"; } || die 'warm run rebuilt the unchanged template or failed'
steps=$(<"$root/fake/count")
echo "clean slot run: $steps fallible steps"

failed=0
for ((at = 1; at <= steps; at++)); do
  rm -f "$state/attest-progress" "$state"/attest-owned-*
  status=$(run "$at" "walk-$at" 1)
  if grep -q 'unbound variable' "$root/out"; then
    cat "$root/out"
    echo "step $at: unbound variable" >&2
    exit 1
  fi
  if [[ $status == 0 ]]; then
    # A tolerated failure (a readiness poll or a probe for the other store).
    [[ $(grep -c '^PASS: slot 1 fresh restart' "$root/out") == 1 ]] || die "step $at: tolerated failure but no pass"
    continue
  fi
  failed=$((failed + 1))
  slot=$(awk '/^FAIL: slot [123] did not pass/ { print $3 }' "$root/out")
  [[ $slot =~ ^[123]$ ]] || {
    cat "$root/out"
    echo "step $at: no FAIL line" >&2
    exit 1
  }
  order=$(grep -n -E "^(DIAG slot $slot:|HOST: failed attestation slot $slot was cleaned up|FAIL: slot $slot did not pass)" "$root/out" |
    awk -F: '{ print substr($2, 1, 4) }' | tr '\n' ' ')
  [[ $order == 'DIAG HOST FAIL ' ]] || {
    cat "$root/out"
    echo "step $at: expected DIAG, cleanup, FAIL in order; got: $order" >&2
    exit 1
  }
  [[ ! -e $state/attest-owned-$slot ]] || {
    echo "step $at: cleaned slot kept its marker" >&2
    exit 1
  }
  # Slots before the failing one are recorded for resumption.
  expected=
  for ((i = 1; i < slot; i++)); do expected+="$i "; done
  [[ $(awk 'NR > 1 {printf "%s ", $2}' "$state/attest-progress") == "$expected" ]] || {
    cat "$state/attest-progress"
    echo "step $at: progress record does not list exactly the passed slots" >&2
    exit 1
  }
done
((failed > 0))
echo "PASS: $failed injected failures each printed DIAG, cleanup and FAIL in order; none hit an unbound variable"

# A cleanup that cannot stop the engine keeps the ownership marker.
rm -f "$state/attest-progress"
status=$(run 0 stopfail 1 FAKE_FAIL_MATCH='engine-1/docker.sock network create' FAKE_STOP_FAILS=1)
{ [[ $status != 0 ]] && grep -q '^HOST: slot 1 still requires cleanup; its ownership marker was retained' "$root/out" &&
  [[ -e $state/attest-owned-1 ]] && grep -q '^FAIL: slot 1 did not pass' "$root/out"; } || die 'unstoppable slot'
rm -f "$state/attest-owned-1"
echo 'PASS: an unstoppable slot reports retained cleanup and keeps its marker for the next preflight'

# A failure while three slots prepare at once is attributed to the slot whose
# own process failed; every prepared slot is cleaned up and none is recorded.
rm -f "$state/attest-progress" "$state"/attest-owned-*
status=$(run 0 prep-fail 3 FAKE_FAIL_MATCH='engine-2/docker.sock network create')
{ [[ $status != 0 ]] && grep -q '^FAIL: slot 2 did not pass (exit [0-9]*); already proven and kept for resume: none$' "$root/out" &&
  grep -q '^DIAG slot 2:' "$root/out" && ! grep -q '^DIAG slot [13]:' "$root/out" &&
  [[ $(grep -c '^HOST: failed attestation slot [123] was cleaned up$' "$root/out") == 3 ]] &&
  [[ -z $(find "$state" -name 'attest-owned-*' -print -quit) ]] &&
  [[ $(grep -n -E '^(DIAG slot 2:|HOST: failed attestation slot 2 was cleaned up|FAIL: slot 2 did not pass)' "$root/out" |
    awk -F: '{ print substr($2, 1, 4) }' | tr '\n' ' ') == 'DIAG HOST FAIL ' ]]; } || die 'concurrent preparation failure not attributed'
echo 'PASS: a failure while slots prepare at once names its own slot and cleans up every prepared slot'

# Resume: fail in slot 2, then re-run under the same binding.
rm -f "$state/attest-progress"
status=$(run 0 clean-count 3)
[[ $status == 0 ]] || die 'clean count run'
# A failure in slot 2's probe phase: slot 1 was proven before it. (Slots
# prepare concurrently, so a step number would not name the same call twice.)
slot2_probe='engine-2/docker.sock exec -i verifier /bin/bash -s -- --checkout'
rm -f "$state/attest-progress"
status=$(run 0 resume 3 FAKE_FAIL_MATCH="$slot2_probe")
{ [[ $status != 0 ]] && grep -q '^FAIL: slot 2 did not pass (exit [0-9]*); already proven and kept for resume: 1$' "$root/out"; } ||
  die 'slot 2 failure did not keep slot 1'
status=$(run 0 resume 3)
{ [[ $status == 0 ]] && grep -q '^RESUME: slot 1 already passed' "$root/out" &&
  ! grep -q 'wsltest-engine@1' "$root/fake/calls" && [[ $(grep -c '^PASS: slot [23] fresh restart' "$root/out") == 2 ]]; } ||
  die 'resume did not skip only slot 1'
[[ ! -e $state/attest-progress || $(awk 'NR > 1 {printf "%s ", $2}' "$state/attest-progress") == '1 2 3 ' ]] || die 'progress after resume'
echo 'PASS: a re-run under the same binding proves only the unproven slots'

# Any binding change, or an expired record, starts over.
status=$(run 0 changed 3)
{ [[ $status == 0 ]] && ! grep -q '^RESUME:' "$root/out" && [[ $(grep -c '^PASS: slot [123] fresh restart' "$root/out") == 3 ]]; } ||
  die 'changed binding resumed'
rm -f "$state/attest-progress"
status=$(run 0 aged 3 FAKE_FAIL_MATCH="$slot2_probe")
read -r saved _ <"$state/attest-progress"
printf '%s %s\n' "$saved" "$(($(date +%s) - 6 * 3600))" >"$root/head"
tail -n +2 "$state/attest-progress" >>"$root/head"
mv "$root/head" "$state/attest-progress"
status=$(run 0 aged 3)
{ [[ $status == 0 ]] && ! grep -q '^RESUME:' "$root/out"; } || die 'expired record resumed'
echo 'PASS: a different binding or an expired record re-proves every slot'

# The verifier refuses tampered archives before anything is streamed.
chmod -R u+w "$images_root"
archive=$images_root/${runner_pin#sha256:}
layer=$(python3 -c 'import json, sys; m = json.load(open(sys.argv[1])); print(m["layers"][0]["digest"][7:], m["config"]["digest"][7:])' \
  "$archive/blobs/sha256/${runner_manifest#sha256:}")
for victim in "${runner_manifest#sha256:}" $layer; do
  victim=$archive/blobs/sha256/$victim
  cp "$victim" "$root/saved"
  printf 'x' >>"$victim"
  if python3 "$images_py" stream "$images_root/${runner_pin#sha256:}" "$runner_pin" >/dev/null 2>&1; then
    echo 'tampered archive streamed' >&2
    exit 1
  fi
  cp "$root/saved" "$victim"
done
ln -sf /etc/passwd "$root/link"
cp -a "$root/link" "$images_root/${runner_pin#sha256:}/blobs/sha256/${dind_manifest#sha256:}"
if python3 "$images_py" verify "$images_root/${runner_pin#sha256:}" "${dind_manifest}" 2>/dev/null; then die 'symlinked blob accepted'; fi
rm "$archive/blobs/sha256/${dind_manifest#sha256:}"
mkfifo "$archive/blobs/sha256/${dind_manifest#sha256:}"
status=0
timeout 5s python3 "$images_py" verify "$archive" "$dind_manifest" >"$root/out" 2>&1 || status=$?
if [[ $status != 1 ]] || ! grep -Fq 'not a regular blob' "$root/out"; then die 'FIFO was not rejected promptly'; fi
rm "$archive/blobs/sha256/${dind_manifest#sha256:}"
if python3 "$images_py" verify "$images_root/${runner_pin#sha256:}" "sha256:../../etc" 2>/dev/null; then die 'path name accepted'; fi
python3 "$images_py" verify "$images_root/${runner_pin#sha256:}" "$runner_pin" >/dev/null
echo 'PASS: the archive verifier rejects modified blobs, symlinks, FIFOs and non-digest names'
# A blob that grows or shrinks after verification never streams extra or
# unchecked bytes: the size is checked at open and reads stop at it.
python3 - "$images_py" "$archive/blobs/sha256/${layer%% *}" "sha256:${layer%% *}" <<'EOF' || die 'grown blob streamed'
import importlib.util, io, os, sys
spec = importlib.util.spec_from_file_location("images", sys.argv[1])
images = importlib.util.module_from_spec(spec)
spec.loader.exec_module(images)
path, value = sys.argv[2:4]
original = open(path, "rb").read()
size = len(original)
def drain(reader):
    with io.BufferedReader(reader, 7) as stream:
        return stream.read()
reader = images.HashingReader(path, value, size)
open(path, "ab").write(b"appended after open")
assert drain(reader) == original
try:
    images.HashingReader(path, value, size)
    sys.exit("grown blob opened")
except images.Invalid:
    pass
open(path, "wb").write(original)
reader = images.HashingReader(path, value, size)
os.truncate(path, size - 1)
try:
    drain(reader)
    sys.exit("truncated blob streamed")
except images.Invalid:
    pass
open(path, "wb").write(original)
EOF
echo 'PASS: a blob that changes size after verification is refused or read only up to its pinned size'

# The run stops before a slot that would exceed the orchestrator budget.
rm -f "$state/attest-progress"
status=$(run 0 budget 3 WSL_CI_ATTEST_HOST_SECONDS=-3 WSL_CI_ATTEST_SLOT_SECONDS=1)
{ [[ $status != 0 ]] && grep -q '^ci-burst: attestation budget exhausted before slot 1 ' "$root/out" &&
  ! grep -q '^DIAG' "$root/out"; } || die 'budget not enforced'
echo 'PASS: a slot that could outlive the budget is not started'

# Fetch: a registry stall is retried with timestamps and backoff, wrong bytes
# from the registry fail at once, and a verified archive is committed read-only.
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'EOF'
set -eu
# The real seam runs skopeo as the fetch UID with HOME and TMPDIR in its
# own fetch directory; never as the caller.
[[ ${FAKE_AS_FETCHER:-} == 1 && $HOME == "$TMPDIR" && $HOME == "$WSL_CI_FETCH_ROOT"/.fetch.* ]] || {
  echo 'skopeo ran outside the fetch identity' >&2
  exit 1
}
n=$(($(cat "$FAKE_STATE/skopeo" 2>/dev/null || echo 0) + 1))
echo "$n" >"$FAKE_STATE/skopeo"
if ((n <= ${FAKE_SKOPEO_FAILS:-0})); then
  echo 'net/http: timeout awaiting response headers' >&2
  exit 1
fi
verb= ref= dest=
for a; do
  case $a in
    inspect | copy) verb=${verb:-$a} ;;
    docker://*@sha256:*) ref=${a#*@} ;;
    oci:*) dest=${a#oci:} ;;
  esac
done
if [[ $verb == inspect ]]; then
  if [[ -n ${FAKE_SKOPEO_WRONG:-} ]]; then echo '{}'; else cat "$FAKE_ARCHIVE/blobs/sha256/${ref#sha256:}"; fi
else
  mkdir -p "$dest"
  cp -r "$FAKE_ARCHIVE/blobs" "$dest/"
fi
EOF
} >"$root/bin/skopeo"
chmod +x "$root/bin/skopeo"
images() {
  # Usage: images fetch|offline [env...]; runs ensure_images on the current
  # archive; prints the status; output in $root/out, registry calls counted.
  local mode=$1 status=0
  shift
  rm -rf "$root/fake"
  mkdir -p "$root/fake"
  # shellcheck disable=SC2016 # The child shell expands its own script.
  env "$@" FAKE_STATE="$root/fake" FAKE_ARCHIVE="$root/archive" PATH="$root/bin:$PATH" SLOTS_LIB="$slots_lib" \
    WSL_CI_FETCH_ROOT="$root/fetch" bash -euo pipefail -c "$(declare -p prefix store_dir state images_root runner_image dind_image)"'
      source "$SLOTS_LIB"
      fail() { printf "ci-burst: %s\n" "$*" >&2; exit 1; }
      sleep() { printf "slept %s\n" "$1" >&2; }
      # Root-only seams: the bandwidth guard, and the fetch UID and its
      # directory. The VM rehearsal exercises the real ones.
      fetch_guard() { : >"$FAKE_STATE/guard"; }
      fetch_share() { mktemp -d "$WSL_CI_FETCH_ROOT/.fetch.XXXXXX"; }
      as_fetcher() {
        local home=$1
        shift
        FAKE_AS_FETCHER=1 HOME=$home TMPDIR=$home "$@"
      }
      ensure_images '"$mode" >"$root/out" 2>&1 || status=$?
  printf '%s\n' "$status"
}
fetch() {
  # Usage: fetch [env...]; starts from an empty archive.
  chmod -R u+w "$images_root"
  rm -rf "${images_root:?}"/*
  images fetch "$@"
}
mkdir -p "$root/fetch"
status=$(fetch FAKE_SKOPEO_FAILS=2)
{ [[ $status == 0 ]] && [[ $(grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z RETRY: fetch attempt [12] failed' "$root/out") == 2 ]] &&
  grep -q '^slept 10$' "$root/out" && grep -q '^slept 30$' "$root/out" &&
  [[ $(grep -c ' FETCHED: ' "$root/out") == 2 ]] && [[ -e $root/fake/guard ]] &&
  [[ -z $(find "$root/fetch" -mindepth 1 -print -quit) ]] &&
  [[ -z $(find "$images_root" -mindepth 2 -perm /0222 -print -quit) ]]; } || die 'fetch retry'
status=$(fetch FAKE_SKOPEO_FAILS=9)
{ [[ $status != 0 ]] && grep -q 'could not fetch .* after 4 attempts' "$root/out" &&
  [[ -z $(find "$images_root" -mindepth 1 -maxdepth 1 ! -name .lock -print -quit) ]]; } || die 'persistent fetch failure'
status=$(fetch FAKE_SKOPEO_WRONG=1)
{ [[ $status != 0 ]] && grep -q 'does not match its pinned digest' "$root/out" && ! grep -q 'RETRY' "$root/out"; } ||
  die 'wrong registry bytes were retried'
echo 'PASS: fetches retry with timestamps and backoff, give up after four attempts, and never retry wrong bytes'

# Even the template builder never contacts a registry. Only attestation may
# replace a missing or corrupted archive; jobs cannot trigger a fetch.
status=$(fetch)
[[ $status == 0 ]] || die 'fetch into an empty archive'
status=$(images offline)
{ [[ $status == 0 && ! -e $root/fake/skopeo ]]; } || die 'offline verification of a present archive'
chmod -R u+w "$images_root"
rm -rf "${images_root:?}/${dind_pin#sha256:}"
status=$(images offline)
{ [[ $status == 78 && ! -e $root/fake/skopeo ]] &&
  grep -q '^ci-burst: image archive for docker:28-dind@.* is missing or does not verify; run sudo ci-burst attest again$' "$root/out"; } ||
  die 'slot fetched or did not stop on a missing archive'
status=$(images fetch)
{ [[ $status == 0 ]] && [[ $(grep -c ' FETCHED: ' "$root/out") == 1 ]]; } || die 'attestation did not fetch the missing archive'
chmod -R u+w "$images_root"
printf 'x' >>"$images_root/${runner_pin#sha256:}/blobs/sha256/${runner_manifest#sha256:}"
status=$(images offline)
{ [[ $status == 78 && ! -e $root/fake/skopeo ]]; } || die 'slot used or fetched over a corrupted archive'
status=$(images fetch)
{ [[ $status == 0 ]] && grep -q ' HOST: removed the archive for ghcr.io/test/runner@.*: it no longer verifies' "$root/out" &&
  [[ $(grep -c ' FETCHED: ' "$root/out") == 1 ]]; } || die 'attestation did not replace a corrupted archive'
echo 'PASS: an offline builder refuses a missing or corrupted archive; only attestation fetches its replacement'
