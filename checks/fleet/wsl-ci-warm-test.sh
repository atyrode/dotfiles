# shellcheck shell=bash
# The warm set (modules/nixos/myparcelle-ci-wsl-slots.sh § Warm set) under
# `set -euo pipefail`, with the real image-archive verifier and a fake docker:
#   - a slot (offline) never calls skopeo or any network tool, whatever is missing;
#   - every verified service image is loaded into the DinD and named as a job
#     asks for it, the warm image's cache reaches the work volume, its Bun the
#     runner's home, and the runner starts with the cache directory set;
#   - an archive that was modified, shortened, grown, replaced by a symlink or
#     is gone is never loaded (the slot continues without it), a file that
#     changes after its check fails the slot, and a poisoned cache is refused
#     by digest before a byte reaches an engine;
#   - the fetch (ci-burst warm) leaves no partial archive, reports every entry
#     it could not get, keeps the rest, and prunes archives no pin names.
# Usage: wsl-ci-warm-test.sh SLOTS_LIB IMAGES_PY FAKE_DOCKER_PY CONTROL_SH
set -euo pipefail
slots_lib=$1 images_py=$2 fake=$3 control=$4
root=$(mktemp -d)
trap 'chmod -R u+w -- "$root"; rm -rf -- "$root"' EXIT
mkdir -p "$root/bin"
printf '#!%s\nexec %s %s "$@"\n' "$(command -v bash)" "$(command -v python3)" "$fake" >"$root/bin/docker"
chmod +x "$root/bin/docker"
# Any network tool a slot starts is recorded, and fails.
for tool in skopeo curl wget; do
  # shellcheck disable=SC2016 # The recorded $* is expanded when the stub runs.
  printf '#!%s\necho "%s was run: $*" >> "$FAKE_STATE/network"\nexit 1\n' "$(command -v bash)" "$tool" >"$root/bin/$tool"
  chmod +x "$root/bin/$tool"
done

# Two synthetic pinned images: a service image behind an index, and the
# project's warm image as a plain manifest.
read -r service_pin warm_pin <<<"$(
  python3 - "$root" <<'EOF'
import gzip, hashlib, io, json, os, sys, tarfile
root = sys.argv[1]
layers = open(os.path.join(root, "layers"), "w")
def build(name, with_index):
    base = os.path.join(root, "archive-" + name)
    blobs = os.path.join(base, "blobs", "sha256")
    os.makedirs(blobs)
    def put(data):
        d = "sha256:" + hashlib.sha256(data).hexdigest()
        open(os.path.join(blobs, d[7:]), "wb").write(data)
        return d, len(data)
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w") as t:
        info = tarfile.TarInfo(name); data = os.urandom(4096) + (name * 1000).encode(); info.size = len(data)
        t.addfile(info, io.BytesIO(data))
    diff = "sha256:" + hashlib.sha256(raw.getvalue()).hexdigest()
    layer, layer_size = put(gzip.compress(raw.getvalue(), mtime=0))
    config, config_size = put(json.dumps({"os": "linux", "architecture": "amd64", "padding": "x" * 120,
        "rootfs": {"type": "layers", "diff_ids": [diff]}}).encode())
    manifest = {"schemaVersion": 2, "mediaType": "application/vnd.docker.distribution.manifest.v2+json",
        "config": {"mediaType": "application/vnd.docker.container.image.v1+json", "digest": config, "size": config_size},
        "layers": [{"mediaType": "application/vnd.docker.image.rootfs.diff.tar.gzip", "digest": layer, "size": layer_size}]}
    m, m_size = put(json.dumps(manifest).encode())
    pin = m
    if with_index:
        index = {"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json", "manifests": [
            {"mediaType": "application/vnd.docker.distribution.manifest.v2+json", "digest": m, "size": m_size,
             "platform": {"os": "linux", "architecture": "amd64"}}]}
        pin, _ = put(json.dumps(index).encode())
    layers.write(f"{m} {json.dumps([diff], separators=(',', ':'))}\n")
    return pin
service = build("service", True)
warm = build("warm", False)
print(service, warm)
EOF
)"
service_ref=docker.io/library/pg:17-alpine@$service_pin
warm_ref=ghcr.io/test/warm@$warm_pin
service_name=docker.io/library/pg:17-alpine

die() {
  [[ ! -f $root/out ]] || cat "$root/out" >&2
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

# Reference parsing: the name a pinned image carries, and what is refused.
[[ $(python3 "$images_py" tag "$service_ref") == "$service_name" ]] || die 'wrong name for a Docker Hub library image'
[[ $(python3 "$images_py" tag docker.io/axllent/mailpit:v1.31.1@"$service_pin") == docker.io/axllent/mailpit:v1.31.1 ]] ||
  die 'wrong name for a Docker Hub user image'
[[ $(python3 "$images_py" tag quay.io/keycloak/keycloak:26.7.2@"$service_pin") == quay.io/keycloak/keycloak:26.7.2 ]] ||
  die 'wrong name for a quay image'
if python3 "$images_py" tag "$warm_ref" 2>/dev/null; then die 'a reference without a tag was accepted as a name'; fi
if python3 "$images_py" tag 'docker.io/library/pg:bad tag@'"$service_pin" 2>/dev/null; then die 'a malformed tag was accepted'; fi

# Controller globals the library expects.
prefix=wsltest
store_dir=$root/store
images_root=$store_dir/images
warm_root=$store_dir/warm
junk=$warm_root/$(printf 'b%.0s' {1..64})
export WSL_CI_IMAGES=$images_py WSL_CI_SKOPEO_POLICY=/dev/null
mkdir -p "$images_root" "$warm_root"

place() { # place NAME PIN: a fresh, sealed copy of an archive in the warm root
  chmod -R u+w "$warm_root/${2#sha256:}" 2>/dev/null || :
  rm -rf "${warm_root:?}/${2#sha256:}"
  cp -r "$root/archive-$1" "$warm_root/${2#sha256:}"
  find "$warm_root/${2#sha256:}" -type f -exec chmod 0444 {} +
}
reset() {
  chmod -R u+w "$warm_root" 2>/dev/null || :
  rm -rf "${warm_root:?}"/*
  place service "$service_pin"
  place warm "$warm_pin"
}

harness() {
  # shellcheck source=modules/nixos/myparcelle-ci-wsl-slots.sh
  source "$slots_lib"
  # shellcheck disable=SC2329 # Called by the sourced library.
  fail() {
    printf 'ci-burst: %s\n' "$*" >&2
    exit 1
  }
  # shellcheck disable=SC2329 # Called by the sourced library.
  sleep() { :; }
  # The fetch's seams (bandwidth guard, fetch UID): the real ones need systemd, nft and a user.
  # shellcheck disable=SC2329 # Called by the sourced library.
  fetch_guard() { :; }
  # shellcheck disable=SC2329 # Called by the sourced library.
  fetch_share() { mktemp -d "$root/share.XXXXXX"; }
  # shellcheck disable=SC2329 # Called by the sourced library.
  as_fetcher() {
    shift
    "$@"
  }
  runner_id=sha256:runner
  "$@"
}

# Usage: run FUNCTION; the exit status goes to $status, output to $root/out,
# the fake engine's record to $root/fake. The test's own functions are
# declared into the child shell.
run() {
  local -a bound=()
  if [[ $1 == warm_race* ]]; then bound=(timeout 20s); fi
  rm -rf "$root/fake"
  mkdir -p "$root/fake"
  cp "$root/layers" "$root/fake/layers"
  status=0
  WSL_CI_SERVICE_IMAGES=$service_ref WSL_CI_WARM_IMAGE=$warm_ref FAKE_STATE=$root/fake PATH=$root/bin:$PATH \
    "${bound[@]}" bash -euo pipefail -c "$(declare -f harness slot_warm grow_after_check fetch_failing prune warm_race); \
      $(declare -p root prefix store_dir images_root warm_root slots_lib images_py junk service_pin warm_pin control); harness $1" \
    >"$root/out" 2>&1 || status=$?
}
calls() { cat "$root/fake/calls" 2>/dev/null || :; }
no_network() { [[ ! -e $root/fake/network ]] || die "a network tool ran: $(cat "$root/fake/network")"; }

slot_warm() {
  ensure_warm offline || :
  warm_load 1
  start_runner 1 /usr/local/bin/myparcelle-ci-entry job
}

# 1. Everything verifies: loads, names, extraction, Bun, runner environment.
reset
run slot_warm
[[ $status == 0 ]] || die 'a verified warm set did not load'
no_network
grep -qE "^nested sha256:[0-9a-f]{64} $service_name\$" "$root/fake/tags" || die 'the service image was not named for the job'
[[ $(grep -c '^' "$root/fake/tags") == 1 ]] || die 'a name was given more than once'
grep -q 'exec -i dind docker --host unix:///var/run/engine/docker.sock load' "$root/fake/calls" || die 'the service image did not go to the DinD'
grep -q '^create --name warm ' "$root/fake/calls" || die 'the warm container was not created'
grep -q 'run --rm -i --pull never --user 0 --volume work:/home/runner/_work' "$root/fake/calls" || die 'the cache did not reach the work volume'
[[ -s $root/fake/extracted ]] || die 'the work volume received nothing'
grep -q '^create --name runner .* --env BUN_INSTALL_CACHE_DIR=/home/runner/_work/.bun-install-cache' "$root/fake/calls" ||
  die 'the runner does not know the cache'
grep -q '^cp warm:/home/runner/.bun -$' "$root/fake/calls" || die "the warm image's Bun was not read"
grep -q '^cp - runner:/home/runner/$' "$root/fake/calls" || die "the warm image's Bun did not reach the runner"
grep -q '^rm warm$' "$root/fake/calls" || die 'the warm container was left behind'
[[ $(calls | tail -n 1) == 'start runner' ]] || die 'the runner did not start last'
printf '%s\n' 'PASS: a verified warm set loads into the slot'

# 2. Nothing archived: the slot goes on without it, and touches no network.
chmod -R u+w "$warm_root"
rm -rf "${warm_root:?}"/*
run slot_warm
[[ $status == 0 ]] || die 'a missing warm set stopped the slot'
no_network
grep -q 'no verified archive for' "$root/out" || die 'a missing archive was not reported'
if grep -q 'load' "$root/fake/calls"; then die 'something was loaded without an archive'; fi
grep -q '^create --name runner ' "$root/fake/calls" || die 'the runner did not start without the warm set'
if grep -q 'BUN_INSTALL_CACHE_DIR' "$root/fake/calls"; then die 'a cache directory was announced without a cache'; fi
printf '%s\n' 'PASS: a slot without a warm set still starts, with no network call'

# 3. A modified, shortened, grown, symlinked or renamed archive is never loaded.
tamper() { # tamper KIND PIN
  local dir=$warm_root/${2#sha256:} blob
  # The smallest blob over 100 bytes: the config, never a hash-only name.
  blob=$(find "$dir/blobs/sha256" -type f -size +100c -printf '%s %p\n' | sort -n | head -n 1 | cut -d ' ' -f 2-)
  chmod -R u+w "$dir"
  case $1 in
    flip) printf 'X' | dd of="$blob" bs=1 seek=40 conv=notrunc status=none ;;
    shrink) truncate -s -5 "$blob" ;;
    grow) printf 'extra' >>"$blob" ;;
    link)
      cp "$blob" "$root/elsewhere"
      rm "$blob"
      ln -s "$root/elsewhere" "$blob"
      ;;
    rename) mv "$dir" "$warm_root/$(printf 'a%.0s' {1..64})" ;;
  esac
}
for kind in flip shrink grow link rename; do
  reset
  tamper "$kind" "$service_pin"
  run slot_warm
  [[ $status == 0 ]] || die "a $kind service archive stopped the slot"
  no_network
  grep -q 'no verified archive for docker.io/library/pg' "$root/out" || die "a $kind service archive was not refused"
  if grep -q 'dind docker .* load' "$root/fake/calls"; then die "a $kind service archive was loaded"; fi
  grep -q '^create --name warm ' "$root/fake/calls" || die "a $kind service archive stopped the intact cache"
  reset
  tamper "$kind" "$warm_pin"
  run slot_warm
  [[ $status == 0 ]] || die "a $kind cache archive stopped the slot"
  grep -q 'no verified archive for ghcr.io/test/warm' "$root/out" || die "a $kind cache archive was not refused"
  if grep -q '^create --name warm ' "$root/fake/calls"; then die "a $kind cache archive reached an engine"; fi
  if grep -q 'BUN_INSTALL_CACHE_DIR' "$root/fake/calls"; then die "a $kind cache was announced to the job"; fi
  grep -q 'dind docker .* load' "$root/fake/calls" || die "a $kind cache archive stopped the intact service image"
done
printf '%s\n' 'PASS: a modified, shortened, grown, symlinked or renamed archive is refused, the rest still loads'

# 4. A file that grows after its check fails the slot instead of loading.
reset
grow_after_check() {
  ensure_warm offline
  local blob
  for blob in "$warm_root"/*/blobs/sha256/*; do
    if (($(stat -c %s "$blob") > 100)); then
      chmod u+w "$blob"
      printf 'extra' >>"$blob"
    fi
  done
  warm_load 1
}
run grow_after_check
[[ $status != 0 ]] || die 'a blob that grew after its check was loaded'
grep -q 'changed during transfer\|could not load the verified archive' "$root/out" || die 'the changed blob was not named'
printf '%s\n' 'PASS: a blob that changes after its check stops the slot'

# 5. The fetch: every skopeo call fails. It reports, leaves nothing partial, keeps the rest.
reset
chmod -R u+w "$warm_root/${warm_pin#sha256:}"
rm -rf "${warm_root:?}/${warm_pin#sha256:}"
fetch_failing() {
  local result=0
  ensure_warm fetch || result=$?
  [[ $result == 1 ]]
  [[ -z $(find "$warm_root" -mindepth 1 -maxdepth 1 -name '.fetch.*' -print -quit) ]]
  [[ -d $warm_root/${service_pin#sha256:} && ! -e $warm_root/${warm_pin#sha256:} ]]
}
run fetch_failing
[[ $status == 0 ]] || die 'a failing fetch left partial state or stopped'
grep -q 'could not fetch ghcr.io/test/warm' "$root/out" || die 'the failed fetch was not reported'
grep -q 'no verified archive for ghcr.io/test/warm' "$root/out" || die 'the missing entry was not reported'
[[ $(grep -c 'skopeo was run' "$root/fake/network") -ge 4 ]] || die 'the fetch did not try the registry'
printf '%s\n' 'PASS: a failing fetch reports, leaves no partial archive and keeps the rest'

# 6. The fetch prunes archives no pin names.
reset
mkdir -p "$junk/blobs"
touch "$junk/blobs/x"
chmod -R a-w "$junk"
prune() {
  ensure_warm fetch || :
  [[ ! -e $junk ]]
}
run prune
[[ $status == 0 ]] || die 'the fetch kept an archive no pin names'
printf '%s\n' 'PASS: the fetch prunes archives no pin names'

# A cache check can share the pre-lift fence, but not a fetch's exclusive lock.
run 'ensure_warm verify'
[[ $status == 0 ]] || die 'complete cached set failed verification'
no_network
exec {lock}>"$warm_root/.lock"
flock -s "$lock"
run 'ensure_warm verify'
[[ $status == 0 ]] || die 'the pre-lift fence blocked offline cache verification'
no_network
flock "$lock"
for mode in verify fetch; do
  run "ensure_warm $mode"
  [[ $status != 0 ]] || die "$mode returned success without acquiring the warm lock"
  no_network
done
exec {lock}>&-
chmod -R u+w "$warm_root/${warm_pin#sha256:}"
rm -rf "${warm_root:?}/${warm_pin#sha256:}"
run 'ensure_warm verify'
[[ $status != 0 ]] || die 'an incomplete cached set passed verification'
no_network
printf '%s\n' 'PASS: cached verification is offline; contention and missing pins never pass'

# Exercise the deployed dispatch, cut and lift paths. Hardware/console checks
# use local seams; real files and flocks order each interleaving deterministically.
# shellcheck disable=SC2329,SC2034 # These functions and globals are used by sourced controller code.
warm_race() {
  local race=$1
  shift
  # shellcheck disable=SC1090
  source <(awk '
    /^(control_lock|exclude_activation|cut_seq|cut_locked|cut_for_stop|hold_lock|hold_unlock|slot_lock|lift_cut|fence_warm_fetch|turn_off|turn_off_locked|stop_slots_locally|attest_reserve|turn_on)\(\) [({]$/ { fn=1 }
    fn { print; if (/^[})]$/) fn=0 }
    /^  warm\)$/ { print "ordinary_warm() {\ncase $1 in"; warm=1 }
    warm { print; if (/^    ;;$/) { print "esac\n}"; warm=0 } }
  ' "$control")
  local state=$root/fake/state runtime=$root/fake/runtime store=$root/fake/jobs.img hold=$root/fake/hold
  local activation_lease=$runtime/lease activation_inhibit=$runtime/inhibit apply_marker=$runtime/marker
  local max_slots=0 WSL_CI_CUT_RULES=cut WSL_CI_LIFT_RULES=lift
  mkdir -p "$state" "$runtime"
  touch "$store" "$activation_lease" "$activation_inhibit" "$state/verified"
  printf '1\n' >"$state/on"
  printf 'on\n' >"$runtime/lifted"
  nft() { printf '%s\n' "$2" >>"$root/fake/nft"; }
  mountpoint() { return 0; }
  open_state() { :; }
  check_host() { :; }
  check_disk_reserve() { :; }
  readlink() { printf 'fixture-generation\n'; }
  attest_caller() { :; }
  burst_status() { [[ ! -f $state/on ]] && printf 'WSL burst off: 0 active slots\n'; }
  hold_id() { if [[ -f $1 ]]; then cat "$1"; else echo absent; fi; }
  replace_hold() { echo fixture-hold >"$1"; }
  systemctl() { :; }
  sync() { :; }
  reconcile_registrations() { :; }
  attest_preflight() { :; }

  case $race in
    before-lock)
      # The dispatcher chose fetch while ON. A cut and a later normal lift
      # happen before it actually obtains the archive. ON looks identical.
      flock() {
        if [[ $1 == -x && $2 == -n && $3 != 7 ]]; then
          cut_for_stop plain
          lift_cut "$(cut_seq)" absent
        fi
        command flock "$@"
      }
      mkdir -p "$junk"
      ordinary_warm warm "$@"
      ;;
    during-fetch)
      # Off runs after the first real attempt failed, while the fetch still
      # holds its lock. Neither a proof nor a new start may repurpose that UID.
      sleep() {
        # shellcheck disable=SC2154 # cut_for_stop sets the handoff mode.
        (cut_for_stop plain && turn_off "$stop_lock_mode") || fail 'stop failed during ordinary warm'
        (attest_reserve attest-reserve fixture-generation absent) >"$root/fake/attest" 2>&1 || :
        (turn_on) >"$root/fake/on" 2>&1 || :
        printf 'restore-ticket\n' >"$apply_marker"
        (turn_on restore restore-ticket) >"$root/fake/restore" 2>&1 || :
        # A boot resume reads a persisted count but has no live interlock.
        printf '2\n' >"$state/on"
        (turn_on resume) >"$root/fake/resume" 2>&1 || :
        [[ $(<"$state/on") == 2 ]] || fail 'resume changed the persisted count while fenced'
        rm -- "$state/on"
      }
      set +e
      (
        set -e
        ordinary_warm warm "$@"
      )
      local fetch_status=$?
      set -e
      [[ $fetch_status == 1 ]]
      [[ ! -e $runtime/lifted && ! -e $activation_inhibit && ! -e $state/on && ! -e $hold && -f $state/verified ]]
      [[ $(<"$apply_marker") == restore-ticket ]]
      [[ $(cat "$root/fake/nft") == cut ]]
      # The failed ordinary fetch has now relinquished the lock. A shared
      # cache reader is not a network client and must not obstruct the proof.
      exec {reader}>"$warm_root/.lock"
      flock -s "$reader"
      (attest_reserve attest-reserve fixture-generation absent)
      [[ $(<"$runtime/lifted") == attest:fixture-hold ]]
      ;;
  esac
}

for caller in '' --auto; do
  run "warm_race before-lock $caller"
  [[ $status == 1 && -d $junk ]] || die 'warm accepted a different ON epoch or pruned without admission'
  [[ $(cat "$root/fake/nft") == $'cut\nlift' ]] || die 'the lock admission race did not run'
  no_network
  rm -rf "$junk"
  run "warm_race during-fetch $caller"
  [[ $status == 0 ]] || die 'stop or fresh attestation failed around an ordinary fetch'
  for admission in on restore resume attest; do
    grep -Fq 'a warm fetch is still active; retry after it exits' "$root/fake/$admission" ||
      die "$admission did not refuse the active fetch before admission"
  done
  [[ $(wc -l <"$root/fake/network") == 1 ]] || die 'ordinary warm retried across the cut'
done
printf '%s\n' 'PASS: manual and timer warm cannot borrow a later ON epoch or a verifier lift; off never waits on the fetch'
